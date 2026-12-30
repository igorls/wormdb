//! Cluster node management — embedded meshguard mesh networking
//!
//! Uses meshguard library directly for:
//!   - Ed25519 identity and deterministic mesh IPs
//!   - SWIM protocol for peer discovery and liveness
//!   - WireGuard interface management (kernel netlink)
//!   - WormWire replication over mesh tunnels

const std = @import("std");
const builtin = @import("builtin");
const meshguard = @import("meshguard");
const storage = @import("../storage/mod.zig");
const event = @import("../event/mod.zig");
const protocol = @import("../protocol/mod.zig");
const wire = @import("../protocol/wire.zig");
const core = @import("../core/mod.zig");
const Command = core.types.Command;

const Store = storage.Store;
const EventBus = event.EventBus;
const NamespaceIndex = @import("../vector/index.zig").NamespaceIndex;
const prefix_root = @import("../proof/prefix_root.zig");
const org_trust = @import("org_trust.zig");
const secure_channel = @import("secure_channel.zig");
const presence = @import("presence.zig");

const Keys = meshguard.identity.Keys;
const Membership = meshguard.discovery.Membership;
const Swim = meshguard.discovery.Swim;
const Seed = meshguard.discovery.Seed;
const Udp = meshguard.net.Udp;
const WgConfig = meshguard.wireguard.Config;
const WgIp = meshguard.wireguard.Ip;
const messages = meshguard.protocol.Messages;

pub const ClusterNode = struct {
    pubkey: [32]u8,
    mesh_ip: [4]u8,
    last_seen_ns: i128,
    state: NodeState,
    name: []const u8,

    pub const NodeState = enum {
        alive,
        suspected,
        dead,
    };
};

pub const ClusterConfig = struct {
    /// Seed node addresses (host:port strings)
    seed_addrs: []const []const u8 = &.{},
    /// Replication factor (0 = replicate to all peers)
    replication_factor: usize = 0,
    /// WormDB port on peer mesh IPs (peers use same port)
    peer_port: u16 = 6389,
    /// Config directory for identity persistence
    config_dir: []const u8 = "/tmp/wormdb",
    /// Use open mode (no trust enforcement)
    open_mode: bool = true,
    /// SWIM gossip port
    gossip_port: u16 = 51821,
    /// WireGuard listen port
    wg_port: u16 = 51830,
    /// Org trust for replication (#63). When set with a node cert, outbound
    /// replication connections use the "W2" org handshake (challenge signed
    /// with the cluster identity key); otherwise legacy "WR" is spoken.
    org_trust: ?*const org_trust.OrgTrust = null,
};

pub const ClusterStatus = struct {
    total_nodes: usize,
    alive_nodes: usize,
    suspected_nodes: usize,
    dead_nodes: usize,
    replication_factor: usize,
    connected_peers: usize,
    mesh_ip: [4]u8,
    enabled: bool,
    proof_checkpoint_records: usize,
    proof_witness_records: usize,
    proof_last_verified_ms: u64,
    anti_entropy_mode: []const u8,
};

/// Maximum concurrent worker threads for `Cluster.scatterVsearch`.
pub const SCATTER_MAX_WORKERS: usize = 16;
/// Default bounded TCP connect timeout per peer on the scatter path (ms).
pub const SCATTER_CONNECT_TIMEOUT_MS: u32 = 1_000;
/// Default per-peer socket send/recv timeout cap on the scatter path (ms).
pub const SCATTER_PEER_TIMEOUT_MS: u32 = 2_000;
/// Default shared scatter deadline across all peer workers (ms).
pub const SCATTER_DEADLINE_MS: u32 = 2_000;

/// Parameters for a scatter-gather vector search (#67). Namespace/metric/
/// mode travel as strings — they are forwarded verbatim as
/// `vsearch_local_raw` args, whose parsing matches `vsearch` exactly.
pub const ScatterParams = struct {
    top_k: usize,
    namespace: []const u8,
    metric: []const u8,
    decay: f32,
    mode: []const u8,
    decay_tau_hours: f32,
    /// Bounded fan-out — at most this many alive peers are queried.
    max_peers: usize = 16,
    /// Bounded TCP connect timeout per peer (ms).
    connect_timeout_ms: u32 = SCATTER_CONNECT_TIMEOUT_MS,
    /// Per-peer socket send/recv timeout cap (ms).
    peer_timeout_ms: u32 = SCATTER_PEER_TIMEOUT_MS,
    /// Shared scatter deadline across all peer workers (ms).
    deadline_ms: u32 = SCATTER_DEADLINE_MS,
};

/// One remote candidate gathered from a peer's `vsearch_local_raw` reply.
pub const ScatterItem = struct {
    key: []const u8,
    score: f32,
    timestamp: u64,
};

/// Result of `Cluster.scatterVsearch`. `items` is deduplicated by key
/// (max score wins), sorted by descending score and capped at `top_k`;
/// all memory is owned by the allocator passed to scatterVsearch.
pub const ScatterResult = struct {
    items: []ScatterItem,
    peers_queried: usize,
    peers_failed: usize,
};

const RootSyncState = enum {
    healthy,
    behind,
    ahead,
    diverged,
    unknown,

    fn name(self: RootSyncState) []const u8 {
        return switch (self) {
            .healthy => "healthy",
            .behind => "behind",
            .ahead => "ahead",
            .diverged => "diverged",
            .unknown => "unknown",
        };
    }
};

const RegSnap = struct {
    prefix: []const u8,
    idx: *NamespaceIndex,
};

const SyncStats = struct {
    synced_set: usize = 0,
    synced_vinsert: usize = 0,
    skipped_bq: usize = 0,
};

/// A persistent WormWire TCP connection to a peer WormDB node.
const PeerConnection = struct {
    mesh_ip: [4]u8,
    /// Real network IP of the peer (from SWIM endpoint exchange).
    /// Used for replication connections instead of mesh IP when available,
    /// since WireGuard tunnels may not be functional (e.g. Docker).
    real_addr: ?[4]u8,
    stream: ?core.compat.net.Stream,
    last_connect_attempt_ns: i128,
    /// Set to true when a new connection is established.
    /// Consumed by replicateWrite to trigger a full-state anti-entropy sync.
    needs_sync: bool,
    /// Set by onPeerDead, cleared by onPeerJoin. Prevents blocking TCP connect
    /// attempts to unreachable peers.
    is_dead: bool,
    root_sync: RootSyncState,
    root_sync_last_ms: u64,
    root_sync_missing_ranges: usize,
    /// Set by a completed W3 handshake: the peer's proven org + session keys.
    /// Null on a legacy (WR) link. Under enforcement a peer without a session
    /// receives nothing (see `Cluster.peerMayReceive`).
    session: ?org_trust.PeerSession = null,
    /// Cipher state for the W3 link; every frame on `stream` goes through it.
    secure: ?secure_channel.SecureStream = null,

    fn connect(self: *PeerConnection, cluster: *const Cluster) void {
        if (self.stream != null) return;
        if (self.is_dead) return;

        const port = cluster.config.peer_port;
        const now = core.compat.nowNs();
        if (now - self.last_connect_attempt_ns < 2_000_000_000) return;
        self.last_connect_attempt_ns = now;

        // Use real network IP (Docker bridge / LAN) if available,
        // fall back to mesh IP (requires WireGuard tunnel).
        const ip = self.real_addr orelse self.mesh_ip;
        const addr = core.compat.net.Address.initIp4(ip, port);
        const stream = core.compat.net.tcpConnectToAddress(addr) catch return;

        // Set send timeout so writeAll to dead peers times out in 2s
        // instead of blocking for 30+ seconds (Linux TCP keepalive default).
        // POSIX-only (std.posix.setsockopt is a compile-error on Windows); the
        // cluster path only runs on Linux, so this is gated rather than ported.
        if (comptime builtin.os.tag == .linux) {
            const timeval = std.posix.timeval{ .sec = 2, .usec = 0 };
            std.posix.setsockopt(stream.getHandle(), std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&timeval)) catch {};
            // The W2 handshake reads the server's challenge — bound that read too.
            std.posix.setsockopt(stream.getHandle(), std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&timeval)) catch {};
        }

        var stream_mut = stream;
        const session = cluster.replOutboundHandshake(&stream_mut) catch |err| {
            std.log.warn("cluster: replication handshake to {d}.{d}.{d}.{d}:{d} failed: {s}", .{
                ip[0], ip[1], ip[2], ip[3], port, @errorName(err),
            });
            stream_mut.close();
            return;
        };

        self.stream = stream_mut;
        self.session = session;
        if (session) |sess| self.secure = secure_channel.SecureStream.init(cluster.allocator, sess.keys);
        self.needs_sync = true;
        std.log.info("cluster: connected to peer {d}.{d}.{d}.{d}:{d}", .{
            ip[0], ip[1], ip[2], ip[3], port,
        });
    }

    fn disconnect(self: *PeerConnection) void {
        if (self.secure) |*sec| sec.deinit();
        self.secure = null;
        if (self.session) |*sess| sess.keys.wipe();
        self.session = null;
        if (self.stream) |*s| {
            s.close();
            self.stream = null;
        }
    }

    fn sendCommand(self: *PeerConnection, cmd: Command) bool {
        if (self.stream == null) return false;
        if (self.secure) |*sec| {
            // W3 link: the frame is sealed into encrypted records and flushed
            // as one message.
            var bound = sec.bind(&self.stream.?);
            wire.writeCommand(&bound, cmd) catch {
                self.disconnect();
                return false;
            };
            bound.flush() catch {
                self.disconnect();
                return false;
            };
            return true;
        }
        // wire.writeCommand takes an anytype writer with a `.writeAll` method;
        // core.compat.net.Stream.writeAll requires `*Stream`, so pass by pointer.
        wire.writeCommand(&self.stream.?, cmd) catch {
            self.disconnect();
            return false;
        };
        return true;
    }
};

pub const Cluster = struct {
    allocator: std.mem.Allocator,
    store: *Store,
    event_bus: *EventBus,
    config: ClusterConfig,
    /// Optional HNSW registry back-reference. When set, the anti-entropy
    /// sync emits VINSERT frames for keys belonging to a registered
    /// namespace (so the peer reconstructs both KV + HNSW in one shot);
    /// other keys still go out as SET. Attached via attachVectorRegistry
    /// after construction — same shape as Store.attachVectorRegistry.
    vector_registry: ?*@import("../vector/index.zig").NamespaceRegistry = null,

    // meshguard components (embedded)
    identity: Keys.KeyPair,
    mesh_ip: [4]u8,
    membership: Membership.MembershipTable,
    swim: ?Swim.SwimProtocol,
    gossip_socket: ?Udp.UdpSocket,

    // Active WormWire replication connections (keyed by mesh IP)
    peers: std.AutoHashMap([4]u8, PeerConnection),
    mutex: core.compat.Mutex,

    // Discovery thread
    discovery_thread: ?std.Thread,
    running: std.atomic.Value(bool),

    // ── Presence deltas (#65) ──
    /// pubkey → last published SWIM state, diffed by the discovery loop's
    /// ~1s presence poll to detect transitions that have no SWIM callback
    /// (alive→suspected, recovery, graceful leave). Guarded by `mutex`
    /// (written by the discovery thread's poll and the SWIM callbacks).
    presence_cache: std.AutoHashMap([32]u8, Membership.PeerState),
    /// Monotonic ns of the last presence poll. Discovery-thread-only.
    last_presence_poll_ns: i128,

    pub fn init(
        allocator: std.mem.Allocator,
        store: *Store,
        event_bus: *EventBus,
        config: ClusterConfig,
    ) Cluster {
        // Generate or load identity
        const kp = Keys.load(allocator, config.config_dir) catch blk: {
            const new_kp = Keys.generate();
            Keys.save(allocator, config.config_dir, new_kp) catch |err| {
                std.log.warn("cluster: failed to save identity: {s}", .{@errorName(err)});
            };
            std.log.info("cluster: generated new identity", .{});
            break :blk new_kp;
        };

        // Derive deterministic mesh IP from public key
        const pub_key = std.crypto.sign.Ed25519.PublicKey.fromBytes(kp.public_key.toBytes()) catch unreachable;
        const mesh_ip = WgIp.deriveFromPubkey(pub_key);
        var ip_buf: [15]u8 = undefined;
        const ip_str = WgIp.formatIp(mesh_ip, &ip_buf);
        std.log.info("cluster: mesh IP {s}", .{ip_str});

        return .{
            .allocator = allocator,
            .store = store,
            .event_bus = event_bus,
            .config = config,
            .identity = kp,
            .mesh_ip = mesh_ip,
            .membership = Membership.MembershipTable.init(allocator, 5000),
            .swim = null,
            .gossip_socket = null,
            .peers = std.AutoHashMap([4]u8, PeerConnection).init(allocator),
            .mutex = .{},
            .discovery_thread = null,
            .running = std.atomic.Value(bool).init(false),
            .presence_cache = std.AutoHashMap([32]u8, Membership.PeerState).init(allocator),
            .last_presence_poll_ns = 0,
        };
    }

    pub fn deinit(self: *Cluster) void {
        self.stop();
        var iter = self.peers.iterator();
        while (iter.next()) |entry| {
            entry.value_ptr.disconnect();
        }
        self.peers.deinit();
        self.presence_cache.deinit();
        self.membership.deinit();
        if (self.gossip_socket) |*s| s.close();
    }

    pub fn attachVectorRegistry(
        self: *Cluster,
        registry: *@import("../vector/index.zig").NamespaceRegistry,
    ) void {
        self.vector_registry = registry;
    }

    pub fn identityPublicKey(self: *const Cluster) [32]u8 {
        return self.identity.public_key.toBytes();
    }

    pub fn signWithIdentity(self: *const Cluster, message: []const u8) ![64]u8 {
        return try Keys.sign(message, self.identity.secret_key);
    }

    /// Open a replication stream's protocol. Without org trust + our node
    /// cert we speak legacy "WR" (unauthenticated, plaintext) and return null;
    /// an enforcing peer rejects that loudly, which is the intended fail-closed
    /// behavior. With a cert we run the mutual "W3" handshake:
    ///
    ///   1. send magic ++ our 32B challenge;
    ///   2. read the server's [32B challenge][cert][sig over the role-labeled
    ///      transcript: both challenges ++ its cert] and verify it — the
    ///      server must prove membership in an org we trust BEFORE we send
    ///      anything else (a rogue gossip joiner can no longer receive a
    ///      full-state dump);
    ///   3. reply [our cert][sig over the client-labeled transcript]; the two
    ///      labels keep either signature from being replayed in the other
    ///      role or as a legacy W2 proof;
    ///   4. derive the per-direction session keys from both identities and
    ///      both challenges; every later byte is an encrypted record.
    ///
    /// Returns the proven peer identity + keys.
    fn replOutboundHandshake(self: *const Cluster, stream: *core.compat.net.Stream) !?org_trust.PeerSession {
        const trust = self.config.org_trust orelse {
            try stream.writeAll(&wire.REPL_MAGIC);
            return null;
        };
        const cert_wire = trust.node_cert_wire orelse {
            if (trust.enforce) {
                std.log.warn("cluster: org trust enforced but no node_cert_path configured — speaking legacy replication (enforcing peers will reject)", .{});
            }
            try stream.writeAll(&wire.REPL_MAGIC);
            return null;
        };

        var client_challenge: [org_trust.CHALLENGE_LEN]u8 = undefined;
        core.compat.randomBytes(&client_challenge);
        try stream.writeAll(&wire.REPL_MAGIC_V3);
        try stream.writeAll(&client_challenge);

        var hello: [org_trust.SERVER_HELLO_LEN]u8 = undefined;
        try readExactFromStream(stream, &hello);
        const server_challenge = hello[0..org_trust.CHALLENGE_LEN];
        const server_cert = hello[org_trust.CHALLENGE_LEN..][0..org_trust.CERT_WIRE_LEN];
        const server_sig = hello[org_trust.CHALLENGE_LEN + org_trust.CERT_WIRE_LEN ..][0..org_trust.SIG_LEN];
        const server = org_trust.verifyW3Server(trust, &client_challenge, server_challenge, server_cert, server_sig) catch |err| {
            std.log.warn("cluster: peer failed to prove org membership: {s}", .{@errorName(err)});
            return err;
        };

        const msg = org_trust.w3ClientMessage(&client_challenge, server_challenge, &cert_wire);
        const sig = try Keys.sign(&msg, self.identity.secret_key);
        try stream.writeAll(&cert_wire);
        try stream.writeAll(&sig);

        const keys = try secure_channel.deriveSessionKeys(.client, self.identity.secret_key, server.node_pubkey, &client_challenge, server_challenge);
        return .{ .org = server, .keys = keys };
    }

    /// Start the mesh network: bind gossip socket, init SWIM, seed peers, start discovery thread.
    pub fn start(self: *Cluster) void {
        if (self.running.load(.acquire)) return;
        self.running.store(true, .release);

        // Bind gossip UDP socket
        self.gossip_socket = Udp.UdpSocket.bind(self.config.gossip_port) catch |err| {
            std.log.err("cluster: failed to bind gossip port {d}: {s}", .{ self.config.gossip_port, @errorName(err) });
            self.running.store(false, .release);
            return;
        };

        // Derive WireGuard X25519 key from Ed25519 identity
        const sk_seed = self.identity.secret_key.seed();
        var hash: [64]u8 = undefined;
        std.crypto.hash.sha2.Sha512.hash(&sk_seed, &hash, .{});
        var wg_private: [32]u8 = hash[0..32].*;
        wg_private[0] &= 248;
        wg_private[31] &= 127;
        wg_private[31] |= 64;

        const wg_public = std.crypto.dh.X25519.recoverPublicKey(wg_private);

        // Setup WireGuard kernel interface (Linux-only: meshguard manages the
        // interface via netlink, which has no Windows/macOS equivalent here).
        // Off Linux the mesh runs over real peer addresses (same fallback used
        // when WG tunnels are unavailable, e.g. Docker).
        if (comptime builtin.os.tag == .linux) {
            WgConfig.setup(.{
                .private_key = wg_private,
                .listen_port = self.config.wg_port,
                .mesh_ip = self.mesh_ip,
            }) catch |err| {
                std.log.warn("cluster: WG interface setup failed: {s} (continuing without WG)", .{@errorName(err)});
            };
        } else {
            std.log.warn("cluster: WireGuard interface management is Linux-only; running mesh over real peer addresses", .{});
        }

        // Initialize SWIM protocol
        self.swim = Swim.SwimProtocol.init(
            &self.membership,
            self.gossip_socket.?,
            .{ .gossip_port = self.config.gossip_port },
            self.identity.public_key.toBytes(),
            wg_public,
            self.mesh_ip,
            self.config.wg_port,
            .{
                .ctx = @ptrCast(self),
                .onPeerJoin = &onPeerJoin,
                .onPeerDead = &onPeerDead,
                .onPeerPunched = &onPeerPunched,
            },
        );

        // Membership trust: with org trust enforced, only nodes that present a
        // certificate from our own org or a granted org may join the gossip
        // mesh at all — anyone else never becomes a peer we connect to. Our
        // own cert rides in gossip so trusted peers admit us in turn.
        if (self.config.org_trust) |trust| {
            if (trust.enforce) {
                if (self.swim) |*swim| {
                    for (trust.grants) |g| swim.addTrustedOrg(g.org_pubkey);
                    if (trust.node_cert) |cert| swim.addTrustedOrg(cert.org_pubkey);
                    if (trust.node_cert_wire) |cert_wire| swim.setOrgCert(cert_wire);
                    swim.enableTrust();
                    std.log.info("cluster: SWIM membership trust enforced ({d} trusted org(s))", .{
                        trust.grants.len + @as(usize, if (trust.node_cert != null) 1 else 0),
                    });
                }
            }
        }

        // Resolve and seed peers (uses libc getaddrinfo for Docker DNS compatibility)
        var seed_buf: [16]messages.Endpoint = undefined;
        var seed_count: usize = 0;
        for (self.config.seed_addrs) |seed_str| {
            if (resolveSeedEndpoint(seed_str)) |ep| {
                if (seed_count < seed_buf.len) {
                    seed_buf[seed_count] = ep;
                    seed_count += 1;
                }
            } else {
                std.log.warn("cluster: failed to resolve seed '{s}'", .{seed_str});
            }
        }

        if (seed_count > 0) {
            std.log.info("cluster: seeding {d} peer(s)", .{seed_count});
            self.swim.?.seedPeers(seed_buf[0..seed_count]);
        }

        std.log.info("cluster: mesh started (gossip:{d}, wg:{d})", .{
            self.config.gossip_port, self.config.wg_port,
        });

        // Start discovery thread (runs SWIM tick loop)
        self.discovery_thread = std.Thread.spawn(core.compat.thread_start, discoveryLoop, .{self}) catch |err| {
            std.log.err("cluster: failed to start discovery thread: {s}", .{@errorName(err)});
            self.running.store(false, .release);
            return;
        };
    }

    pub fn stop(self: *Cluster) void {
        if (!self.running.load(.acquire)) return;

        // Broadcast leave to peers before shutdown
        if (self.swim) |*s| s.broadcastLeave();

        self.running.store(false, .release);
        if (self.discovery_thread) |t| {
            t.join();
            self.discovery_thread = null;
        }

        // Teardown WireGuard interface (Linux-only; see start()).
        if (comptime builtin.os.tag == .linux) {
            WgConfig.teardown(WgConfig.DEFAULT_IFNAME) catch {};
        }
    }

    /// Reconcile the peer map from SWIM membership, then for every peer
    /// (alive or newly resurrected): connect + run anti-entropy if needed.
    /// Caller must hold `self.mutex`.
    ///
    /// Shared by `replicateWrite`, `replicateVinsert`, and `replicateVdelete`
    /// so any replicable event can wake a dormant peer and trigger sync.
    fn ensurePeersConnectedLocked(self: *Cluster) void {
        // ── Reconcile peer map from SWIM ──
        var swim_iter = self.membership.peers.iterator();
        while (swim_iter.next()) |swim_entry| {
            const swim_peer = swim_entry.value_ptr;
            if (swim_peer.state != .alive) continue;

            const real_addr: ?[4]u8 = if (swim_peer.gossip_endpoint) |ep| ep.addr else null;

            if (self.peers.getPtr(swim_peer.mesh_ip)) |pc| {
                if (pc.is_dead) {
                    pc.is_dead = false;
                    pc.needs_sync = true;
                    if (real_addr != null) pc.real_addr = real_addr;
                    var ip_buf: [15]u8 = undefined;
                    const ip_str = WgIp.formatIp(swim_peer.mesh_ip, &ip_buf);
                    std.log.info("cluster: peer alive again {s}", .{ip_str});
                }
            } else {
                self.peers.put(swim_peer.mesh_ip, PeerConnection{
                    .mesh_ip = swim_peer.mesh_ip,
                    .real_addr = real_addr,
                    .stream = null,
                    .last_connect_attempt_ns = 0,
                    .needs_sync = true,
                    .is_dead = false,
                    .root_sync = .unknown,
                    .root_sync_last_ms = 0,
                    .root_sync_missing_ranges = 0,
                }) catch {};
                var ip_buf: [15]u8 = undefined;
                const ip_str = WgIp.formatIp(swim_peer.mesh_ip, &ip_buf);
                std.log.info("cluster: discovered peer from SWIM {s}", .{ip_str});
            }
        }

        // ── Connect + anti-entropy sync per peer ──
        var iter = self.peers.iterator();
        while (iter.next()) |entry| {
            var peer = entry.value_ptr;
            peer.connect(self);

            if (peer.needs_sync and peer.stream != null) {
                peer.needs_sync = false;
                // Sync sends run inside store iteration (shard locks held) and
                // may only consult the delegated-trust cache — warm it here.
                self.refreshDynamicTrust();
                var ip_buf: [15]u8 = undefined;
                const ip_str = WgIp.formatIp(peer.mesh_ip, &ip_buf);
                std.log.info("cluster: anti-entropy sync starting for {s}", .{ip_str});

                var reg_snap = self.snapshotVectorRegistry();
                defer reg_snap.deinit(self.allocator);

                if (self.tryRootAntiEntropy(peer, reg_snap.items)) |result| {
                    switch (result) {
                        .healthy => {
                            std.log.info("cluster: root sync healthy for {s}; full sync skipped", .{ip_str});
                            continue;
                        },
                        .repaired => |stats| {
                            std.log.info("cluster: root sync repaired {s} — {d} SET, {d} VINSERT, {d} bq-skipped", .{
                                ip_str,
                                stats.synced_set,
                                stats.synced_vinsert,
                                stats.skipped_bq,
                            });
                            continue;
                        },
                        .fallback => {},
                    }
                } else |err| {
                    std.log.debug("cluster: root sync probe failed for {s}: {s}", .{ ip_str, @errorName(err) });
                }

                var sync_ctx = FullSyncCtx{
                    .cluster = self,
                    .peer = peer,
                    .reg_snap = reg_snap.items,
                };
                self.store.iterateAll(@ptrCast(&sync_ctx), fullSyncCallback);

                std.log.info("cluster: sync to {s} — {d} SET, {d} VINSERT, {d} bq-skipped", .{
                    ip_str,
                    sync_ctx.stats.synced_set,
                    sync_ctx.stats.synced_vinsert,
                    sync_ctx.stats.skipped_bq,
                });
            }
        }
    }

    // ── Outbound authorization ──────────────────────────────────────────
    //
    // Inbound writes are checked by the receiving node (`replicationKeyAuthorized`).
    // These are the mirror image for what WE send: under org-trust enforcement a
    // peer must have completed the W3 handshake, and a peer from another org only
    // receives the key prefixes its static grant or a delegated trust-log capability
    // covers. Members of our own org receive everything.

    /// May `peer` receive `key`? `may_refresh` must be false while store shard
    /// locks are held (the delegated-trust fold scans the store).
    fn peerMayReceive(self: *const Cluster, peer: *const PeerConnection, key: []const u8, may_refresh: bool) bool {
        const trust = self.config.org_trust orelse return true;
        if (!trust.enforce) return true;
        const session = peer.session orelse return false;
        const org = session.org.org_pubkey;
        if (trust.sameOrg(org)) return true;
        if (trust.keyAuthorized(org, key)) return true;
        const dynamic = trust.dynamic orelse return false;
        return if (may_refresh)
            dynamic.authorized(org, key, org_trust.CAP_READ)
        else
            dynamic.authorizedCached(org, key, org_trust.CAP_READ);
    }

    /// Every item of a bulk frame must be in scope — one frame, one decision.
    fn peerMayReceiveAll(self: *const Cluster, peer: *const PeerConnection, items: []const Command.VbulkinsertParams.BulkItem) bool {
        for (items) |item| {
            if (!self.peerMayReceive(peer, item.key, true)) return false;
        }
        return true;
    }

    /// Proof-layer requests carry no key; under enforcement they still go only
    /// to peers that completed the mutual handshake.
    fn peerAuthenticated(self: *const Cluster, peer: *const PeerConnection) bool {
        const trust = self.config.org_trust orelse return true;
        if (!trust.enforce) return true;
        return peer.session != null;
    }

    fn refreshDynamicTrust(self: *const Cluster) void {
        const trust = self.config.org_trust orelse return;
        if (trust.dynamic) |dynamic| dynamic.refresh();
    }

    fn snapshotVectorRegistry(self: *Cluster) std.ArrayListUnmanaged(RegSnap) {
        var reg_snap: std.ArrayListUnmanaged(RegSnap) = .empty;
        if (self.vector_registry) |reg| {
            reg.lock.lockShared();
            defer reg.lock.unlockShared();
            var ri = reg.map.iterator();
            while (ri.next()) |e| {
                reg_snap.append(self.allocator, .{
                    .prefix = e.key_ptr.*,
                    .idx = e.value_ptr.*,
                }) catch break;
            }
        }
        return reg_snap;
    }

    const FullSyncCtx = struct {
        cluster: *Cluster,
        peer: *PeerConnection,
        reg_snap: []const RegSnap,
        stats: SyncStats = .{},
    };

    fn fullSyncCallback(raw_ctx: *anyopaque, key: []const u8, value: []const u8, is_worm: bool) void {
        const ctx: *FullSyncCtx = @ptrCast(@alignCast(raw_ctx));
        ctx.cluster.sendStoreEntryToPeer(ctx.peer, ctx.reg_snap, key, value, is_worm, &ctx.stats);
    }

    fn matchNamespace(reg_snap: []const RegSnap, key: []const u8) ?*const RegSnap {
        for (reg_snap) |*r| {
            if (std.mem.startsWith(u8, key, r.prefix)) return r;
        }
        return null;
    }

    fn sendStoreEntryToPeer(
        self: *Cluster,
        peer: *PeerConnection,
        reg_snap: []const RegSnap,
        key: []const u8,
        value: []const u8,
        is_worm: bool,
        stats: *SyncStats,
    ) void {
        // Outbound scope: a foreign-org peer only receives keys its grants
        // cover. Runs inside the store iteration (shard locks held), so this
        // is a cache-only check.
        if (!self.peerMayReceive(peer, key, false)) return;
        const BQ_PREFIX = "bq:";
        if (std.mem.startsWith(u8, key, BQ_PREFIX)) {
            const stripped = key[BQ_PREFIX.len..];
            if (matchNamespace(reg_snap, stripped) != null) {
                stats.skipped_bq += 1;
                return;
            }
        }

        if (matchNamespace(reg_snap, key)) |r| {
            r.idx.lock.lockShared();
            defer r.idx.lock.unlockShared();

            if (r.idx.nodeIdFor(key)) |node_id| {
                const ts = r.idx.timestamps.items[node_id];
                if (peer.sendCommand(.{ .vinsert = .{
                    .key = key,
                    .vector = value,
                    .worm = is_worm,
                    .namespace = r.prefix,
                    .metric = r.idx.metric.name(),
                    .timestamp = ts,
                } })) {
                    stats.synced_vinsert += 1;
                }
                return;
            }
        }

        if (peer.sendCommand(.{ .set = .{
            .key = key,
            .value = value,
            .worm = is_worm,
        } })) {
            stats.synced_set += 1;
        }
    }

    const RootAntiEntropyResult = union(enum) {
        healthy,
        repaired: SyncStats,
        fallback,
    };

    fn tryRootAntiEntropy(
        self: *Cluster,
        peer: *PeerConnection,
        reg_snap: []const RegSnap,
    ) !RootAntiEntropyResult {
        const prefix = "";
        const local = try prefix_root.compute(self.allocator, self.store, prefix, 0);
        const remote = try self.requestPeerPrefixRoot(peer, prefix, 0);
        const now_ms: u64 = @intCast(core.compat.nowMs());

        if (local.entry_count == remote.entry_count and std.mem.eql(u8, local.root[0..], remote.root[0..])) {
            peer.root_sync = .healthy;
            peer.root_sync_last_ms = now_ms;
            peer.root_sync_missing_ranges = 0;
            return .healthy;
        }

        if (remote.entry_count < local.entry_count) {
            const local_prefix = try prefix_root.computeFirstN(self.allocator, self.store, prefix, remote.entry_count);
            if (std.mem.eql(u8, local_prefix.root[0..], remote.root[0..])) {
                const results = try self.store.scanPrefixFirst(prefix, 0, self.allocator);
                defer freeScanResults(self.allocator, results);
                if (remote.entry_count > results.len) {
                    peer.root_sync = .unknown;
                    peer.root_sync_last_ms = now_ms;
                    peer.root_sync_missing_ranges = 0;
                    return .fallback;
                }

                var stats: SyncStats = .{};
                for (results[remote.entry_count..]) |r| {
                    self.sendStoreEntryToPeer(peer, reg_snap, r.key, r.value, r.is_worm, &stats);
                }

                peer.root_sync = .behind;
                peer.root_sync_last_ms = now_ms;
                peer.root_sync_missing_ranges = 1;
                return RootAntiEntropyResult{ .repaired = stats };
            }
        }

        peer.root_sync = if (remote.entry_count > local.entry_count) .ahead else .diverged;
        peer.root_sync_last_ms = now_ms;
        peer.root_sync_missing_ranges = if (peer.root_sync == .diverged) 1 else 0;
        return .fallback;
    }

    const PeerRootSummary = struct {
        entry_count: usize,
        root: prefix_root.Hash,
    };

    fn requestPeerPrefixRoot(
        self: *Cluster,
        peer: *PeerConnection,
        prefix: []const u8,
        first_limit: usize,
    ) !PeerRootSummary {
        const ip = peer.real_addr orelse peer.mesh_ip;
        const addr = core.compat.net.Address.initIp4(ip, self.config.peer_port);
        var stream = try core.compat.net.tcpConnectToAddress(addr);
        defer stream.close();

        if (comptime builtin.os.tag == .linux) {
            const timeval = std.posix.timeval{ .sec = 2, .usec = 0 };
            std.posix.setsockopt(stream.getHandle(), std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&timeval)) catch {};
            std.posix.setsockopt(stream.getHandle(), std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&timeval)) catch {};
        }

        // Same protocol negotiation as persistent peer connections: mutual W3
        // handshake (encrypted) when we can authenticate, legacy WR otherwise.
        const session = try self.replOutboundHandshake(&stream);
        var secure: ?secure_channel.SecureStream = if (session) |sess| secure_channel.SecureStream.init(self.allocator, sess.keys) else null;
        defer if (secure) |*sec| sec.deinit();
        var io = secure_channel.Transport{ .stream = &stream, .secure = if (secure) |*sec| sec else null };

        var limit_buf: [48]u8 = undefined;
        const limit_arg = try std.fmt.bufPrint(&limit_buf, "limit={d}", .{first_limit});
        var args = [_][]const u8{ prefix, limit_arg };
        try wire.writeCommand(&io, .{ .exec = .{
            .procedure = "proof_prefix_root",
            .args = args[0..],
        } });
        try io.flush();

        const response = try wire.readResponseAlloc(&io, self.allocator);
        defer protocol.deinitResponse(self.allocator, response);

        return switch (response) {
            .value => |maybe_value| parsePeerRootSummary(self.allocator, maybe_value orelse return error.Corruption),
            .err => error.Corruption,
            else => error.Corruption,
        };
    }

    fn parsePeerRootSummary(allocator: std.mem.Allocator, payload: []const u8) !PeerRootSummary {
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload, .{});
        defer parsed.deinit();

        const obj = parsed.value.object;
        const alg = obj.get("root_alg") orelse return error.Corruption;
        if (alg != .string or !std.mem.eql(u8, alg.string, prefix_root.ROOT_ALG)) return error.Corruption;

        const count_value = obj.get("entry_count") orelse return error.Corruption;
        if (count_value != .integer or count_value.integer < 0) return error.Corruption;

        const root_value = obj.get("root") orelse return error.Corruption;
        if (root_value != .string) return error.Corruption;
        return .{
            .entry_count = @intCast(count_value.integer),
            .root = try parseRootHex(root_value.string),
        };
    }

    fn parseRootHex(hex: []const u8) !prefix_root.Hash {
        if (hex.len != prefix_root.HASH_LEN * 2) return error.Corruption;
        var out: prefix_root.Hash = undefined;
        for (&out, 0..) |*byte, i| {
            const hi = try hexNibble(hex[i * 2]);
            const lo = try hexNibble(hex[i * 2 + 1]);
            byte.* = (hi << 4) | lo;
        }
        return out;
    }

    fn hexNibble(c: u8) !u8 {
        return switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => error.Corruption,
        };
    }

    fn freeScanResults(allocator: std.mem.Allocator, results: []Store.ScanResult) void {
        for (results) |r| {
            allocator.free(r.key);
            allocator.free(r.value);
        }
        allocator.free(results);
    }

    // ── Scatter-gather vector search (#67) ──

    const ScatterSlot = struct {
        payload: ?[]const u8 = null,
    };

    const ScatterWork = struct {
        cluster: *Cluster,
        targets: []const [4]u8,
        slots: []ScatterSlot,
        query_b64: []const u8,
        params: ScatterParams,
        deadline_ns: i128,
        next_idx: std.atomic.Value(usize),
    };

    fn scatterWorkerRun(work: *ScatterWork) void {
        while (true) {
            const idx = work.next_idx.fetchAdd(1, .acq_rel);
            if (idx >= work.targets.len) break;
            const payload = work.cluster.queryPeerVsearchLocalRaw(
                work.cluster.allocator,
                work.targets[idx],
                work.query_b64,
                work.params,
                work.deadline_ns,
            ) catch continue;
            work.slots[idx].payload = payload;
        }
    }

    fn remainingScatterMs(deadline_ns: i128) ?u32 {
        const rem_ns = deadline_ns - core.compat.nowNs();
        if (rem_ns <= 0) return null;
        // Ceiling division to milliseconds so a sub-millisecond budget never
        // truncates to 0 (which POSIX SO_SNDTIMEO/SO_RCVTIMEO treat as infinite).
        const rem_ms = @divTrunc(rem_ns + 999_999, 1_000_000);
        return @intCast(@min(rem_ms, std.math.maxInt(u32)));
    }

    /// Scatter a vector search to alive peers as `EXEC vsearch_local_raw`
    /// sub-queries over one-shot replication connections, and gather the
    /// per-peer top-K lists into a deduplicated global candidate set.
    ///
    /// Fans out concurrently across up to `min(targets.len, SCATTER_MAX_WORKERS)`
    /// workers (falling back to the calling thread when `targets.len <= 1`, on
    /// single-threaded builds, or if thread spawn fails). Each peer query
    /// enforces a bounded TCP connect timeout and shares a scatter deadline so
    /// one slow or unreachable peer cannot stall healthy peers or extend total
    /// latency past `params.deadline_ms`.
    ///
    /// Workers allocate from `self.allocator` (thread-safe) and store payloads
    /// in pre-allocated index-ordered slots; after joining, the coordinator
    /// merges payloads sequentially in target index order, copying kept keys
    /// into `allocator` and freeing all worker buffers.
    ///
    /// Per-peer failures (connect, timeout, error response, malformed JSON)
    /// are counted in `peers_failed` and never fail the whole scatter —
    /// callers surface partial results.
    ///
    /// All returned memory (item keys, items slice) is owned by `allocator`
    /// (the calling procedure's arena in practice).
    pub fn scatterVsearch(
        self: *Cluster,
        allocator: std.mem.Allocator,
        query: []align(1) const f32,
        params: ScatterParams,
    ) !ScatterResult {
        // 1. Snapshot up to max_peers ALIVE peers under the membership
        //    read lock (#65 convention — SWIM thread owns the writes).
        var mesh_ips: std.ArrayListUnmanaged([4]u8) = .empty;
        defer mesh_ips.deinit(allocator);
        {
            const zio = core.compat.io();
            self.membership.lock.lockSharedUncancelable(zio);
            defer self.membership.lock.unlockShared(zio);
            var iter = self.membership.peers.iterator();
            while (iter.next()) |entry| {
                if (mesh_ips.items.len >= params.max_peers) break;
                if (entry.value_ptr.state != .alive) continue;
                try mesh_ips.append(allocator, entry.value_ptr.mesh_ip);
            }
        }

        // 2. Resolve each mesh IP to the best route — the SWIM-discovered
        //    real address when known (WG tunnels may not be functional,
        //    e.g. Docker), falling back to the mesh IP. Same chain as
        //    requestPeerPrefixRoot / PeerConnection.connect.
        var targets: std.ArrayListUnmanaged([4]u8) = .empty;
        defer targets.deinit(allocator);
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            for (mesh_ips.items) |mip| {
                if (self.peers.getPtr(mip)) |pc| {
                    if (pc.is_dead) continue;
                    try targets.append(allocator, pc.real_addr orelse mip);
                } else {
                    try targets.append(allocator, mip);
                }
            }
        }

        if (targets.items.len == 0) {
            return .{
                .items = try allocator.alloc(ScatterItem, 0),
                .peers_queried = 0,
                .peers_failed = 0,
            };
        }

        // 3. Encode the query once: standard base64 of the raw f32 bytes
        //    (little-endian on every supported target).
        const query_bytes = std.mem.sliceAsBytes(query);
        const b64_len = std.base64.standard.Encoder.calcSize(query_bytes.len);
        const query_b64 = try allocator.alloc(u8, b64_len);
        defer allocator.free(query_b64);
        _ = std.base64.standard.Encoder.encode(query_b64, query_bytes);

        // 4. Bounded parallel fan-out with a shared scatter deadline.
        //    Workers allocate exclusively from `self.allocator` (thread-safe)
        //    and write outcomes into disjoint pre-allocated index slots.
        const slots = try self.allocator.alloc(ScatterSlot, targets.items.len);
        @memset(slots, .{ .payload = null });
        defer {
            for (slots) |slot| {
                if (slot.payload) |p| self.allocator.free(p);
            }
            self.allocator.free(slots);
        }

        const deadline_ns: i128 = core.compat.nowNs() + @as(i128, params.deadline_ms) * 1_000_000;
        var work = ScatterWork{
            .cluster = self,
            .targets = targets.items,
            .slots = slots,
            .query_b64 = query_b64,
            .params = params,
            .deadline_ns = deadline_ns,
            .next_idx = std.atomic.Value(usize).init(0),
        };

        const worker_count = @min(targets.items.len, SCATTER_MAX_WORKERS);
        if (comptime !builtin.single_threaded) {
            if (worker_count > 1) {
                var threads: [SCATTER_MAX_WORKERS - 1]std.Thread = undefined;
                var spawned: usize = 0;
                defer for (threads[0..spawned]) |th| th.join();

                for (0..worker_count - 1) |_| {
                    threads[spawned] = std.Thread.spawn(
                        core.compat.thread_start,
                        scatterWorkerRun,
                        .{&work},
                    ) catch break;
                    spawned += 1;
                }
                // Calling thread participates as worker 0 and drains any
                // remaining targets if thread spawn failed.
                scatterWorkerRun(&work);
            } else {
                scatterWorkerRun(&work);
            }
        } else {
            scatterWorkerRun(&work);
        }

        // 5. Deterministic index-order merge on the calling thread; dedup by
        //    key keeping max score (first-seen wins ties). Kept keys are
        //    copied into `allocator` while worker buffers are freed by defer.
        var index = std.StringHashMap(usize).init(allocator);
        defer index.deinit();
        var items: std.ArrayListUnmanaged(ScatterItem) = .empty;
        defer items.deinit(allocator);
        var items_transferred = false;
        errdefer if (!items_transferred) {
            for (items.items) |it| allocator.free(it.key);
        };

        var failed: usize = 0;
        for (slots) |slot| {
            const payload = slot.payload orelse {
                failed += 1;
                continue;
            };
            mergeScatterPayload(allocator, payload, &index, &items) catch {
                failed += 1;
                continue;
            };
        }

        // 6. Global order + cap. Per-peer k == global k is provably
        //    sufficient: the global top-K is a subset of the union of
        //    per-node top-Ks.
        std.sort.heap(ScatterItem, items.items, {}, struct {
            fn greater(_: void, a: ScatterItem, b: ScatterItem) bool {
                return a.score > b.score;
            }
        }.greater);
        const n = @min(items.items.len, params.top_k);
        const out = try allocator.dupe(ScatterItem, items.items[0..n]);
        for (items.items[n..]) |dropped| {
            allocator.free(dropped.key);
        }
        items_transferred = true;

        return .{
            .items = out,
            .peers_queried = targets.items.len,
            .peers_failed = failed,
        };
    }

    /// One-shot `EXEC vsearch_local_raw` against a single peer. Uses a bounded
    /// TCP connect timeout and enforces the lesser of `params.peer_timeout_ms`
    /// and the remaining shared `deadline_ns` on socket I/O, runs the #63
    /// outbound handshake (W3 mutual org challenge when a node cert is
    /// configured, legacy WR otherwise), sends one WormWire exec frame, and
    /// reads one response. Returns the peer's JSON payload (owned by
    /// `allocator`).
    fn queryPeerVsearchLocalRaw(
        self: *Cluster,
        allocator: std.mem.Allocator,
        ip: [4]u8,
        query_b64: []const u8,
        params: ScatterParams,
        deadline_ns: i128,
    ) ![]const u8 {
        const rem_before_connect = remainingScatterMs(deadline_ns) orelse return error.Timeout;
        const connect_timeout_ms = @min(params.connect_timeout_ms, rem_before_connect);
        if (connect_timeout_ms == 0) return error.Timeout;

        const addr = core.compat.net.Address.initIp4(ip, self.config.peer_port);
        var stream = try core.compat.net.tcpConnectToAddressTimeout(addr, connect_timeout_ms);
        defer stream.close();

        const rem_after_connect = remainingScatterMs(deadline_ns) orelse return error.Timeout;
        const io_timeout_ms = @min(params.peer_timeout_ms, rem_after_connect);
        if (io_timeout_ms == 0) return error.Timeout;

        if (comptime builtin.os.tag == .linux) {
            const timeval = std.posix.timeval{
                .sec = @intCast(io_timeout_ms / 1000),
                .usec = @intCast((io_timeout_ms % 1000) * 1000),
            };
            std.posix.setsockopt(stream.getHandle(), std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&timeval)) catch {};
            std.posix.setsockopt(stream.getHandle(), std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&timeval)) catch {};
        }
        const per_peer_limit_ns = core.compat.nowNs() + @as(i128, io_timeout_ms) * 1_000_000;
        stream.read_limit_ns = @min(deadline_ns, per_peer_limit_ns);
        stream.write_timeout_ms = io_timeout_ms;

        // Same protocol negotiation as persistent peer connections: mutual W3
        // handshake (encrypted) when we can authenticate, legacy WR otherwise.
        const session = try self.replOutboundHandshake(&stream);
        var secure: ?secure_channel.SecureStream = if (session) |sess| secure_channel.SecureStream.init(allocator, sess.keys) else null;
        defer if (secure) |*sec| sec.deinit();
        var io = secure_channel.Transport{ .stream = &stream, .secure = if (secure) |*sec| sec else null };

        var topk_buf: [24]u8 = undefined;
        var decay_buf: [48]u8 = undefined;
        var tau_buf: [48]u8 = undefined;
        const topk_arg = try std.fmt.bufPrint(&topk_buf, "{d}", .{params.top_k});
        const decay_arg = try std.fmt.bufPrint(&decay_buf, "{d}", .{params.decay});
        const tau_arg = try std.fmt.bufPrint(&tau_buf, "{d}", .{params.decay_tau_hours});
        var args = [_][]const u8{
            query_b64, topk_arg, params.namespace, params.metric, decay_arg, params.mode, tau_arg,
        };
        try wire.writeCommand(&io, .{ .exec = .{
            .procedure = "vsearch_local_raw",
            .args = args[0..],
        } });
        try io.flush();

        const response = try wire.readResponseAlloc(&io, allocator);

        return switch (response) {
            .value => |maybe_value| maybe_value orelse error.Corruption,
            else => blk: {
                protocol.deinitResponse(allocator, response);
                break :blk error.Corruption;
            },
        };
    }

    /// Parse one peer's `[{"k","s","ts"},...]` payload and merge it into
    /// the running dedup set: unknown keys append, known keys keep the
    /// higher score (strict `>`, so the first-seen entry wins ties).
    fn mergeScatterPayload(
        allocator: std.mem.Allocator,
        payload: []const u8,
        index: *std.StringHashMap(usize),
        items: *std.ArrayListUnmanaged(ScatterItem),
    ) !void {
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload, .{});
        defer parsed.deinit();
        if (parsed.value != .array) return error.Corruption;

        for (parsed.value.array.items) |it| {
            if (it != .object) return error.Corruption;

            const k = it.object.get("k") orelse return error.Corruption;
            if (k != .string) return error.Corruption;

            const s = it.object.get("s") orelse return error.Corruption;
            const score: f32 = switch (s) {
                .float => @floatCast(s.float),
                .integer => @floatFromInt(s.integer),
                else => return error.Corruption,
            };

            const ts_value = it.object.get("ts") orelse return error.Corruption;
            if (ts_value != .integer) return error.Corruption;
            const ts: u64 = if (ts_value.integer < 0) 0 else @intCast(ts_value.integer);

            if (index.get(k.string)) |i| {
                if (score > items.items[i].score) {
                    items.items[i].score = score;
                    items.items[i].timestamp = ts;
                }
            } else {
                // Dupe the key out of the JSON parse tree before it is freed.
                const key_copy = try allocator.dupe(u8, k.string);
                errdefer allocator.free(key_copy);
                try items.append(allocator, .{ .key = key_copy, .score = score, .timestamp = ts });
                try index.put(key_copy, items.items.len - 1);
            }
        }
    }

    /// Replicate a SET to all alive peers via WormWire.
    /// Also triggers anti-entropy full-state sync on newly connected peers.
    pub fn replicateWrite(self: *Cluster, key: []const u8, value: []const u8, is_worm: bool) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.ensurePeersConnectedLocked();

        var iter = self.peers.iterator();
        while (iter.next()) |entry| {
            var peer = entry.value_ptr;
            if (!self.peerMayReceive(peer, key, true)) continue;
            _ = peer.sendCommand(.{ .set = .{
                .key = key,
                .value = value,
                .worm = is_worm,
            } });
        }
    }

    /// Replicate a VINSERT to all alive peers. Carries vector bytes +
    /// metric + origin timestamp so peers update store + BQ + HNSW as a
    /// single unit. Triggers anti-entropy sync if a peer needs it.
    pub fn replicateVinsert(
        self: *Cluster,
        params: Command.VinsertParams,
    ) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.ensurePeersConnectedLocked();

        var iter = self.peers.iterator();
        while (iter.next()) |entry| {
            var peer = entry.value_ptr;
            if (!self.peerMayReceive(peer, params.key, true)) continue;
            _ = peer.sendCommand(.{ .vinsert = params });
        }
    }

    /// Replicate a VBULKINSERT to all alive peers. Best-effort — individual
    /// peer failures are swallowed so one stuck peer can't block writes.
    pub fn replicateVbulkinsert(
        self: *Cluster,
        params: Command.VbulkinsertParams,
    ) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.ensurePeersConnectedLocked();

        var iter = self.peers.iterator();
        while (iter.next()) |entry| {
            var peer = entry.value_ptr;
            if (!self.peerMayReceiveAll(peer, params.items)) continue;
            _ = peer.sendCommand(.{ .vbulkinsert = params });
        }
    }

    /// Replicate a VDELETE to all alive peers.
    pub fn replicateVdelete(
        self: *Cluster,
        key: []const u8,
        namespace: []const u8,
    ) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.ensurePeersConnectedLocked();

        var iter = self.peers.iterator();
        while (iter.next()) |entry| {
            var peer = entry.value_ptr;
            if (!self.peerMayReceive(peer, key, true)) continue;
            _ = peer.sendCommand(.{ .vdelete = .{ .key = key, .namespace = namespace } });
        }
    }

    /// Ask currently connected/alive peers to countersign an append-log
    /// checkpoint using their local cluster identity. The peer-side TCP
    /// replication handler only accepts this one EXEC over REPL_MAGIC.
    pub fn requestCheckpointWitnesses(
        self: *Cluster,
        log_id: []const u8,
        checkpoint_hash_hex: []const u8,
    ) !usize {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.ensurePeersConnectedLocked();

        var requested: usize = 0;
        var args = [_][]const u8{ log_id, checkpoint_hash_hex };
        var iter = self.peers.iterator();
        while (iter.next()) |entry| {
            var peer = entry.value_ptr;
            if (!self.peerAuthenticated(peer)) continue;
            if (peer.sendCommand(.{ .exec = .{
                .procedure = "append_log_witness",
                .args = args[0..],
            } })) {
                requested += 1;
            }
        }
        return requested;
    }

    /// Replicate a RaBitQ params install (centroid + rotation) to all
    /// alive peers. Issued by `EXEC vrabitq` *before* its re-encode pass
    /// streams the per-vector bq:* SETs, so peers have the params in
    /// hand when the encoded entries arrive on the same connection (TCP
    /// preserves ordering per peer).
    ///
    /// The frame is large (d=128: 64 KiB; d=1536: ~9 MiB) but one-shot
    /// per namespace per `vrabitq` invocation. The same anti-entropy
    /// reconnect logic that other replicate paths rely on covers peers
    /// that drop mid-broadcast — the next vrabitq run will resend.
    pub fn replicateVrabitqInstall(
        self: *Cluster,
        params: Command.VrabitqInstallParams,
    ) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.ensurePeersConnectedLocked();

        var iter = self.peers.iterator();
        while (iter.next()) |entry| {
            var peer = entry.value_ptr;
            if (!self.peerMayReceive(peer, params.namespace, true)) continue;
            _ = peer.sendCommand(.{ .vrabitq_install = params });
        }
    }

    /// Replicate a DEL to all alive peers via WormWire.
    pub fn replicateDelete(self: *Cluster, key: []const u8) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        var iter = self.peers.iterator();
        while (iter.next()) |entry| {
            var peer = entry.value_ptr;
            peer.connect(self);
            if (!self.peerMayReceive(peer, key, true)) continue;
            _ = peer.sendCommand(.{ .delete = key });
        }
    }

    pub fn handleReplicatedWrite(self: *Cluster, key: []const u8, value: []const u8, is_worm: bool) !void {
        _ = self;
        _ = key;
        _ = value;
        _ = is_worm;
    }

    pub fn status(self: *Cluster) ClusterStatus {
        self.mutex.lock();
        defer self.mutex.unlock();

        var proof_last_verified_ms: u64 = 0;
        var peer_iter = self.peers.iterator();
        while (peer_iter.next()) |entry| {
            proof_last_verified_ms = @max(proof_last_verified_ms, entry.value_ptr.root_sync_last_ms);
        }

        return .{
            .total_nodes = self.membership.count(),
            .alive_nodes = self.membership.countByState(.alive),
            .suspected_nodes = self.membership.countByState(.suspected),
            .dead_nodes = self.membership.countByState(.dead),
            .replication_factor = self.config.replication_factor,
            .connected_peers = self.peers.count(),
            .mesh_ip = self.mesh_ip,
            .enabled = true,
            .proof_checkpoint_records = self.store.countPrefix("proof:append-log-checkpoint:v1:"),
            .proof_witness_records = self.store.countPrefix("proof:append-log-witness:v1:"),
            .proof_last_verified_ms = proof_last_verified_ms,
            .anti_entropy_mode = "root",
        };
    }

    /// Return peer list with per-peer details for monitoring/failover.
    /// Format: one line per field, peers separated by blank lines.
    ///   self_mesh_ip=10.99.x.x
    ///   self_port=6389
    ///   ---
    ///   mesh_ip=10.99.x.x
    ///   state=alive|suspected|dead|left
    ///   gossip_endpoint=1.2.3.4:51821
    ///   wormwire=connected|disconnected
    ///   ---
    pub fn peerList(self: *Cluster, allocator: std.mem.Allocator) ![]const u8 {
        self.mutex.lock();
        defer self.mutex.unlock();

        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(allocator);

        // Self identity
        try buf.print(allocator, "self_mesh_ip={d}.{d}.{d}.{d}\n", .{
            self.mesh_ip[0], self.mesh_ip[1], self.mesh_ip[2], self.mesh_ip[3],
        });
        try buf.print(allocator, "self_port={d}\n", .{self.config.peer_port});
        try buf.appendSlice(allocator, "---\n");

        // Iterate SWIM membership table
        var iter = self.membership.peers.iterator();
        while (iter.next()) |entry| {
            const peer = entry.value_ptr;

            try buf.print(allocator, "mesh_ip={d}.{d}.{d}.{d}\n", .{
                peer.mesh_ip[0], peer.mesh_ip[1], peer.mesh_ip[2], peer.mesh_ip[3],
            });

            const state_str: []const u8 = switch (peer.state) {
                .alive => "alive",
                .suspected => "suspected",
                .dead => "dead",
                .left => "left",
            };
            try buf.print(allocator, "state={s}\n", .{state_str});

            if (peer.gossip_endpoint) |ep| {
                var ep_buf: [32]u8 = undefined;
                const ep_str = ep.format(&ep_buf);
                try buf.print(allocator, "gossip_endpoint={s}\n", .{ep_str});
            }

            // Check if we have an active WormWire TCP connection to this peer
            const has_conn = if (self.peers.getPtr(peer.mesh_ip)) |pc|
                pc.stream != null
            else
                false;
            try buf.print(allocator, "wormwire={s}\n", .{if (has_conn) "connected" else "disconnected"});
            if (self.peers.getPtr(peer.mesh_ip)) |pc| {
                try buf.print(allocator, "root_sync={s}\n", .{pc.root_sync.name()});
                try buf.print(allocator, "root_sync_last_ms={d}\n", .{pc.root_sync_last_ms});
                try buf.print(allocator, "root_sync_missing_ranges={d}\n", .{pc.root_sync_missing_ranges});
            } else {
                try buf.appendSlice(allocator, "root_sync=unknown\n");
                try buf.appendSlice(allocator, "root_sync_last_ms=0\n");
                try buf.appendSlice(allocator, "root_sync_missing_ranges=0\n");
            }

            try buf.appendSlice(allocator, "---\n");
        }

        return buf.toOwnedSlice(allocator);
    }

    // ── SWIM event callbacks ──

    fn onPeerJoin(ctx: *anyopaque, peer: *const Membership.Peer) void {
        const self: *Cluster = @ptrCast(@alignCast(ctx));

        // Derive mesh IP for this peer
        const pub_key = std.crypto.sign.Ed25519.PublicKey.fromBytes(peer.pubkey) catch return;
        const peer_mesh_ip = WgIp.deriveFromPubkey(pub_key);

        var ip_buf: [15]u8 = undefined;
        const ip_str = WgIp.formatIp(peer_mesh_ip, &ip_buf);
        std.log.info("cluster: peer joined {s}", .{ip_str});

        // Add WormWire replication connection
        self.mutex.lock();
        defer self.mutex.unlock();

        // Extract real network IP from SWIM gossip endpoint (e.g. Docker bridge IP).
        // This is the address SWIM actually received messages from — the real route.
        const real_addr: ?[4]u8 = if (peer.gossip_endpoint) |ep| ep.addr else null;

        if (!self.peers.contains(peer_mesh_ip)) {
            self.peers.put(peer_mesh_ip, PeerConnection{
                .mesh_ip = peer_mesh_ip,
                .real_addr = real_addr,
                .stream = null,
                .last_connect_attempt_ns = 0,
                .needs_sync = true,
                .is_dead = false,
                .root_sync = .unknown,
                .root_sync_last_ms = 0,
                .root_sync_missing_ranges = 0,
            }) catch {};
        } else {
            // Peer returning after death — clear dead flag and update address
            if (self.peers.getPtr(peer_mesh_ip)) |conn| {
                conn.is_dead = false;
                conn.needs_sync = true;
                conn.root_sync = .unknown;
                if (real_addr != null) conn.real_addr = real_addr;
            }
        }

        if (real_addr) |ra| {
            var ra_buf: [15]u8 = undefined;
            const ra_str = WgIp.formatIp(ra, &ra_buf);
            std.log.info("cluster: peer real addr = {s}", .{ra_str});
        }

        // Presence delta: seed the state-diff cache (so the ~1s poll doesn't
        // re-emit this transition) and push the join event.
        self.presence_cache.put(peer.pubkey, .alive) catch {};
        self.publishPresence(presence.joinJson(
            self.allocator,
            peer.pubkey,
            peer.name,
            peer_mesh_ip,
            core.compat.nowMs(),
        ));
    }

    fn onPeerDead(ctx: *anyopaque, pubkey: [32]u8) void {
        const self: *Cluster = @ptrCast(@alignCast(ctx));

        const pub_key = std.crypto.sign.Ed25519.PublicKey.fromBytes(pubkey) catch return;
        const peer_mesh_ip = WgIp.deriveFromPubkey(pub_key);

        var ip_buf: [15]u8 = undefined;
        const ip_str = WgIp.formatIp(peer_mesh_ip, &ip_buf);
        std.log.info("cluster: peer dead {s}", .{ip_str});

        self.mutex.lock();
        defer self.mutex.unlock();

        // Disconnect but keep in the map — when replicateWrite attempts
        // reconnect and succeeds, needs_sync will trigger anti-entropy.
        if (self.peers.getPtr(peer_mesh_ip)) |p| {
            p.disconnect();
            p.is_dead = true;
            // Reset connect backoff so we retry promptly when peer returns
            p.last_connect_attempt_ns = 0;
        }

        // Presence delta: record dead in the diff cache (no duplicate emit
        // from the poll) and push the event.
        self.presence_cache.put(pubkey, .dead) catch {};
        self.publishPresence(presence.stateEventJson(
            self.allocator,
            .dead,
            pubkey,
            core.compat.nowMs(),
        ));
    }

    fn onPeerPunched(ctx: *anyopaque, peer: *const Membership.Peer, endpoint: messages.Endpoint) void {
        const self: *Cluster = @ptrCast(@alignCast(ctx));

        // Derive mesh IP to look up the peer connection
        const pub_key = std.crypto.sign.Ed25519.PublicKey.fromBytes(peer.pubkey) catch return;
        const peer_mesh_ip = WgIp.deriveFromPubkey(pub_key);

        // Store the peer's real network IP so replication can connect
        // without requiring a functional WireGuard tunnel.
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.peers.getPtr(peer_mesh_ip)) |conn| {
            conn.real_addr = endpoint.addr;
            var ip_buf: [15]u8 = undefined;
            const ip_str = WgIp.formatIp(endpoint.addr, &ip_buf);
            std.log.info("cluster: peer punched, real IP = {s}:{d}", .{ ip_str, endpoint.port });
        }

        // Presence delta: NAT hole punched — publish the discovered endpoint.
        self.publishPresence(presence.punchedJson(
            self.allocator,
            peer.pubkey,
            endpoint.addr,
            endpoint.port,
            core.compat.nowMs(),
        ));
    }

    // ── Presence deltas (#65) ──

    /// Publish a presence delta built by one of the presence.zig JSON
    /// builders. Best-effort: build/publish failures are swallowed (the bus
    /// copies the message, so the slice is freed immediately after).
    fn publishPresence(self: *Cluster, msg_or_err: anyerror![]u8) void {
        const msg = msg_or_err catch return;
        defer self.allocator.free(msg);
        self.event_bus.publish(presence.CHANNEL, msg) catch {};
    }

    /// Minimum interval between membership state-diff polls (~1s).
    const PRESENCE_POLL_INTERVAL_NS: i128 = 1_000_000_000;

    /// Poll SWIM membership and publish presence deltas for state transitions
    /// that have no SWIM callback (alive→suspected, suspected→alive recovery,
    /// dead→alive rejoin, graceful leave). Time-gated so the tick loop's hot
    /// path stays cheap; the snapshot is taken under the membership table's
    /// shared lock (required for readers outside the SWIM thread's writes),
    /// and the diff cache is updated under the cluster mutex.
    fn pollPresenceTransitions(self: *Cluster) void {
        const now = core.compat.nowNs();
        if (now - self.last_presence_poll_ns < PRESENCE_POLL_INTERVAL_NS) return;
        self.last_presence_poll_ns = now;

        // Snapshot (pubkey, state) pairs under the membership read lock.
        var snapshot: std.ArrayListUnmanaged(presence.PeerSnapshot) = .empty;
        defer snapshot.deinit(self.allocator);
        {
            const zio = core.compat.io();
            self.membership.lock.lockSharedUncancelable(zio);
            defer self.membership.lock.unlockShared(zio);
            snapshot.ensureTotalCapacity(self.allocator, self.membership.peers.count()) catch return;
            var iter = self.membership.peers.iterator();
            while (iter.next()) |entry| {
                snapshot.appendAssumeCapacity(.{
                    .pubkey = entry.key_ptr.*,
                    .state = entry.value_ptr.state,
                });
            }
        }

        // Diff against the cached states under the cluster mutex.
        var events: [64]presence.StateEvent = undefined;
        var count: usize = 0;
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            count = presence.diffStates(&self.presence_cache, snapshot.items, &events);
        }

        const ts = core.compat.nowMs();
        for (events[0..count]) |ev| {
            self.publishPresence(presence.stateEventJson(self.allocator, ev.kind, ev.pubkey, ts));
        }
    }

    // ── Discovery loop (background thread) ──

    fn discoveryLoop(self: *Cluster) void {
        while (self.running.load(.acquire)) {
            if (self.swim) |*s| {
                s.tick() catch |err| {
                    std.log.warn("cluster: swim tick error: {s}", .{@errorName(err)});
                };
            }
            self.pollPresenceTransitions();
        }
    }
};

/// Read exactly `buf.len` bytes from a raw stream (pre-framing handshake I/O).
fn readExactFromStream(stream: *core.compat.net.Stream, buf: []u8) !void {
    var done: usize = 0;
    while (done < buf.len) {
        const n = try stream.read(buf[done..]);
        if (n == 0) return error.EndOfStream;
        done += n;
    }
}

/// Resolve a "host:port" seed string into a meshguard Endpoint.
/// Tries IP parsing first, then falls back to libc getaddrinfo for hostname resolution.
fn resolveSeedEndpoint(seed_str: []const u8) ?messages.Endpoint {
    // Split host:port
    const colon_idx = std.mem.lastIndexOfScalar(u8, seed_str, ':') orelse return null;
    const host = seed_str[0..colon_idx];
    const port_str = seed_str[colon_idx + 1 ..];
    const port = std.fmt.parseInt(u16, port_str, 10) catch return null;

    // Try direct IP parsing first
    if (parseIpv4(host)) |addr| {
        return .{ .addr = addr, .port = port };
    }

    // Hostname: resolve via libc getaddrinfo (works with Docker DNS). The
    // @cImport of netdb.h/arpa/inet.h is POSIX-only; clustering is disabled off
    // Linux, so an unresolved hostname seed simply fails there.
    if (comptime builtin.os.tag == .linux) {
        const c = struct {
            const AF_INET: c_int = 2;
            const SOCK_DGRAM: c_int = 2;
            const in_addr = extern struct {
                s_addr: u32,
            };
            const struct_sockaddr_in = extern struct {
                sin_family: u16,
                sin_port: u16,
                sin_addr: in_addr,
                sin_zero: [8]u8,
            };
            const struct_addrinfo = extern struct {
                ai_flags: c_int,
                ai_family: c_int,
                ai_socktype: c_int,
                ai_protocol: c_int,
                ai_addrlen: u32,
                ai_addr: ?*anyopaque,
                ai_canonname: ?[*:0]u8,
                ai_next: ?*@This(),
            };
            extern "c" fn getaddrinfo(node: [*:0]const u8, service: ?[*:0]const u8, hints: ?*const struct_addrinfo, res: *?*struct_addrinfo) c_int;
            extern "c" fn freeaddrinfo(res: *struct_addrinfo) void;
        };

        // Null-terminate the hostname for C
        var host_buf: [256:0]u8 = undefined;
        if (host.len >= host_buf.len) return null;
        @memcpy(host_buf[0..host.len], host);
        host_buf[host.len] = 0;

        var hints: c.struct_addrinfo = std.mem.zeroes(c.struct_addrinfo);
        hints.ai_family = c.AF_INET; // IPv4 only
        hints.ai_socktype = c.SOCK_DGRAM;

        var result: ?*c.struct_addrinfo = null;
        const rc = c.getaddrinfo(&host_buf, null, &hints, &result);
        if (rc != 0 or result == null) return null;
        defer c.freeaddrinfo(result.?);

        // Extract IPv4 address from the first result
        const sa: *const c.struct_sockaddr_in = @ptrCast(@alignCast(result.?.ai_addr));
        const addr_bytes: [4]u8 = @bitCast(sa.sin_addr.s_addr);

        var ip_buf: [15]u8 = undefined;
        const ip_str = std.fmt.bufPrint(&ip_buf, "{d}.{d}.{d}.{d}", .{ addr_bytes[0], addr_bytes[1], addr_bytes[2], addr_bytes[3] }) catch return null;
        std.log.info("cluster: resolved seed '{s}' → {s}:{d}", .{ host, ip_str, port });

        return .{ .addr = addr_bytes, .port = port };
    }

    return null;
}

fn parseIpv4(ip_str: []const u8) ?[4]u8 {
    var result: [4]u8 = undefined;
    var dot_count: usize = 0;
    var current: u16 = 0;
    var octet_idx: usize = 0;

    for (ip_str) |c| {
        if (c == '.') {
            if (current > 255 or octet_idx >= 4) return null;
            result[octet_idx] = @intCast(current);
            octet_idx += 1;
            dot_count += 1;
            current = 0;
        } else if (c >= '0' and c <= '9') {
            current = current * 10 + (c - '0');
        } else return null;
    }

    if (dot_count != 3 or octet_idx != 3 or current > 255) return null;
    result[3] = @intCast(current);
    return result;
}

const MockScatterPeer = struct {
    listener: core.compat.net.ServerCompat,
    delay_ms: i64,
    reply_json: ?[]const u8,
    stop: *std.atomic.Value(bool),

    fn run(self: *MockScatterPeer) void {
        var conn = self.listener.accept() catch return;
        defer conn.stream.close();
        conn.stream.beginRead(2_000, false);

        var magic: [2]u8 = undefined;
        readExactFromStream(&conn.stream, &magic) catch return;

        const cmd = wire.readFrameAlloc(&conn.stream, std.testing.allocator) catch return;
        defer protocol.deinitCommand(std.testing.allocator, cmd);

        if (self.delay_ms > 0) {
            core.compat.io().sleep(.fromMilliseconds(self.delay_ms), .awake) catch {};
        }

        if (self.reply_json) |payload| {
            wire.writeResponse(&conn.stream, .{ .value = payload }) catch return;
        } else {
            while (!self.stop.load(.acquire)) {
                core.compat.io().sleep(.fromMilliseconds(10), .awake) catch {};
            }
        }
    }
};

fn addTestAlivePeer(cluster: *Cluster, id_byte: u8, ip: [4]u8) !void {
    var pubkey: [32]u8 = @splat(0);
    pubkey[0] = id_byte;
    try cluster.membership.peers.put(pubkey, .{
        .pubkey = pubkey,
        .name = "",
        .state = .alive,
        .gossip_endpoint = null,
        .wg_pubkey = null,
        .mesh_ip = ip,
        .wg_port = 51830,
        .lamport = 1,
        .last_seen_ns = 0,
        .suspected_at_ns = null,
        .last_rtt_ns = null,
        .handshake_complete = true,
    });
}

test "Cluster.scatterVsearch: 4 delayed peers execute in parallel" {
    if (comptime builtin.os.tag != .linux or builtin.single_threaded) return error.SkipZigTest;
    const testing = std.testing;

    const ips = [_][4]u8{
        .{ 127, 0, 0, 2 },
        .{ 127, 0, 0, 3 },
        .{ 127, 0, 0, 4 },
        .{ 127, 0, 0, 5 },
    };
    const replies = [_][]const u8{
        "[{\"k\":\"vec:t:p1\",\"s\":0.91,\"ts\":10},{\"k\":\"vec:t:shared\",\"s\":0.50,\"ts\":11}]",
        "[{\"k\":\"vec:t:p2\",\"s\":0.82,\"ts\":20},{\"k\":\"vec:t:shared\",\"s\":0.95,\"ts\":21}]",
        "[{\"k\":\"vec:t:p3\",\"s\":0.73,\"ts\":30}]",
        "[{\"k\":\"vec:t:p4\",\"s\":0.64,\"ts\":40}]",
    };

    var stop = std.atomic.Value(bool).init(false);
    var peers: [4]MockScatterPeer = undefined;
    var bound: usize = 0;
    defer for (peers[0..bound]) |*p| p.listener.deinit();

    // Bind first peer on ephemeral port 0, then bind remaining distinct loopback IPs on the same port.
    peers[0] = .{
        .listener = try core.compat.net.Address.initIp4(ips[0], 0).listen(.{ .reuse_address = true }),
        .delay_ms = 100,
        .reply_json = replies[0],
        .stop = &stop,
    };
    bound = 1;
    const port = peers[0].listener.getPort();
    for (1..ips.len) |i| {
        peers[i] = .{
            .listener = try core.compat.net.Address.initIp4(ips[i], port).listen(.{ .reuse_address = true }),
            .delay_ms = 100,
            .reply_json = replies[i],
            .stop = &stop,
        };
        bound += 1;
    }

    var threads: [4]std.Thread = undefined;
    var spawned: usize = 0;
    defer {
        stop.store(true, .release);
        for (threads[0..spawned]) |th| th.join();
    }
    for (0..peers.len) |i| {
        threads[i] = try std.Thread.spawn(core.compat.thread_start, MockScatterPeer.run, .{&peers[i]});
        spawned += 1;
    }

    var store = try Store.init(testing.allocator, core.config.Config{ .persistence = .none });
    defer store.deinit();
    var event_bus = EventBus.init(testing.allocator);
    defer event_bus.deinit();
    var cluster = Cluster.init(testing.allocator, &store, &event_bus, .{
        .peer_port = port,
        .config_dir = "/tmp/wormdb-scatter-test-par",
        .open_mode = true,
    });
    defer cluster.deinit();

    for (ips, 0..) |ip, i| {
        try addTestAlivePeer(&cluster, @intCast(i + 1), ip);
    }

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const query = [_]f32{ 1.0, 0.0, 0.0, 0.0 };

    const t0 = core.compat.nowNs();
    const res = try cluster.scatterVsearch(arena_state.allocator(), &query, .{
        .top_k = 5,
        .namespace = "vec:t:",
        .metric = "cosine",
        .decay = 0.0,
        .mode = "auto",
        .decay_tau_hours = 168.0,
    });
    const elapsed_ms = @divTrunc(core.compat.nowNs() - t0, 1_000_000);

    try testing.expectEqual(@as(usize, 4), res.peers_queried);
    try testing.expectEqual(@as(usize, 0), res.peers_failed);
    try testing.expectEqual(@as(usize, 5), res.items.len);
    // Dedup kept the max score (0.95) for vec:t:shared.
    try testing.expectEqualStrings("vec:t:shared", res.items[0].key);
    try testing.expectApproxEqAbs(@as(f32, 0.95), res.items[0].score, 1e-6);
    try testing.expectEqual(@as(u64, 21), res.items[0].timestamp);
    // Parallel execution should complete near ~100ms, well under sequential ~400ms.
    try testing.expect(elapsed_ms < 280);
}

test "Cluster.scatterVsearch: deterministic index-order merge on equal scores" {
    if (comptime builtin.os.tag != .linux or builtin.single_threaded) return error.SkipZigTest;
    const testing = std.testing;

    const ip_a = [4]u8{ 127, 0, 0, 6 };
    const ip_b = [4]u8{ 127, 0, 0, 7 };

    var store = try Store.init(testing.allocator, core.config.Config{ .persistence = .none });
    defer store.deinit();
    var event_bus = EventBus.init(testing.allocator);
    defer event_bus.deinit();
    var cluster = Cluster.init(testing.allocator, &store, &event_bus, .{
        .peer_port = 0,
        .config_dir = "/tmp/wormdb-scatter-test-tie",
        .open_mode = true,
    });
    defer cluster.deinit();

    try addTestAlivePeer(&cluster, 10, ip_a);
    try addTestAlivePeer(&cluster, 20, ip_b);

    // Determine exact target index order from membership table iteration so
    // index 0 is made intentionally slower than index 1.
    var ordered_ips: [2][4]u8 = undefined;
    var count: usize = 0;
    var iter = cluster.membership.peers.iterator();
    while (iter.next()) |entry| {
        ordered_ips[count] = entry.value_ptr.mesh_ip;
        count += 1;
    }
    try testing.expectEqual(@as(usize, 2), count);

    var stop = std.atomic.Value(bool).init(false);
    var peers: [2]MockScatterPeer = undefined;
    peers[0] = .{
        .listener = try core.compat.net.Address.initIp4(ordered_ips[0], 0).listen(.{ .reuse_address = true }),
        .delay_ms = 120, // index 0 responds LATER
        .reply_json = "[{\"k\":\"vec:t:tie\",\"s\":0.80,\"ts\":111}]",
        .stop = &stop,
    };
    defer peers[0].listener.deinit();
    const port = peers[0].listener.getPort();
    cluster.config.peer_port = port;

    peers[1] = .{
        .listener = try core.compat.net.Address.initIp4(ordered_ips[1], port).listen(.{ .reuse_address = true }),
        .delay_ms = 0, // index 1 responds IMMEDIATELY
        .reply_json = "[{\"k\":\"vec:t:tie\",\"s\":0.80,\"ts\":222}]",
        .stop = &stop,
    };
    defer peers[1].listener.deinit();

    var threads: [2]std.Thread = undefined;
    var spawned: usize = 0;
    defer {
        stop.store(true, .release);
        for (threads[0..spawned]) |th| th.join();
    }
    for (0..2) |i| {
        threads[i] = try std.Thread.spawn(core.compat.thread_start, MockScatterPeer.run, .{&peers[i]});
        spawned += 1;
    }

    const query = [_]f32{ 1.0, 0.0, 0.0, 0.0 };
    const res = try cluster.scatterVsearch(testing.allocator, &query, .{
        .top_k = 5,
        .namespace = "vec:t:",
        .metric = "cosine",
        .decay = 0.0,
        .mode = "auto",
        .decay_tau_hours = 168.0,
    });
    defer {
        for (res.items) |it| testing.allocator.free(it.key);
        testing.allocator.free(res.items);
    }

    try testing.expectEqual(@as(usize, 2), res.peers_queried);
    try testing.expectEqual(@as(usize, 0), res.peers_failed);
    try testing.expectEqual(@as(usize, 1), res.items.len);
    // Index 0 must win the tie (ts=111) even though index 1 arrived 120ms earlier.
    try testing.expectEqual(@as(u64, 111), res.items[0].timestamp);
}

test "Cluster.scatterVsearch: stalled peer isolated by shared deadline" {
    if (comptime builtin.os.tag != .linux or builtin.single_threaded) return error.SkipZigTest;
    const testing = std.testing;

    const ips = [_][4]u8{
        .{ 127, 0, 0, 8 },
        .{ 127, 0, 0, 9 },
        .{ 127, 0, 0, 10 },
        .{ 127, 0, 0, 11 },
    };
    const replies = [_]?[]const u8{
        "[{\"k\":\"vec:t:ok1\",\"s\":0.90,\"ts\":1}]",
        null, // stalled peer: never replies
        "[{\"k\":\"vec:t:ok2\",\"s\":0.80,\"ts\":2}]",
        "[{\"k\":\"vec:t:ok3\",\"s\":0.70,\"ts\":3}]",
    };

    var stop = std.atomic.Value(bool).init(false);
    var peers: [4]MockScatterPeer = undefined;
    var bound: usize = 0;
    defer for (peers[0..bound]) |*p| p.listener.deinit();

    peers[0] = .{
        .listener = try core.compat.net.Address.initIp4(ips[0], 0).listen(.{ .reuse_address = true }),
        .delay_ms = 10,
        .reply_json = replies[0],
        .stop = &stop,
    };
    bound = 1;
    const port = peers[0].listener.getPort();
    for (1..ips.len) |i| {
        peers[i] = .{
            .listener = try core.compat.net.Address.initIp4(ips[i], port).listen(.{ .reuse_address = true }),
            .delay_ms = 10,
            .reply_json = replies[i],
            .stop = &stop,
        };
        bound += 1;
    }

    var threads: [4]std.Thread = undefined;
    var spawned: usize = 0;
    defer {
        stop.store(true, .release);
        for (threads[0..spawned]) |th| th.join();
    }
    for (0..peers.len) |i| {
        threads[i] = try std.Thread.spawn(core.compat.thread_start, MockScatterPeer.run, .{&peers[i]});
        spawned += 1;
    }

    var store = try Store.init(testing.allocator, core.config.Config{ .persistence = .none });
    defer store.deinit();
    var event_bus = EventBus.init(testing.allocator);
    defer event_bus.deinit();
    var cluster = Cluster.init(testing.allocator, &store, &event_bus, .{
        .peer_port = port,
        .config_dir = "/tmp/wormdb-scatter-test-deadline",
        .open_mode = true,
    });
    defer cluster.deinit();

    for (ips, 0..) |ip, i| {
        try addTestAlivePeer(&cluster, @intCast(30 + i), ip);
    }

    const query = [_]f32{ 1.0, 0.0, 0.0, 0.0 };
    const t0 = core.compat.nowNs();
    const res = try cluster.scatterVsearch(testing.allocator, &query, .{
        .top_k = 5,
        .namespace = "vec:t:",
        .metric = "cosine",
        .decay = 0.0,
        .mode = "auto",
        .decay_tau_hours = 168.0,
        .connect_timeout_ms = 250,
        .peer_timeout_ms = 2_000,
        .deadline_ms = 250,
    });
    defer {
        for (res.items) |it| testing.allocator.free(it.key);
        testing.allocator.free(res.items);
    }
    const elapsed_ms = @divTrunc(core.compat.nowNs() - t0, 1_000_000);

    try testing.expectEqual(@as(usize, 4), res.peers_queried);
    try testing.expectEqual(@as(usize, 1), res.peers_failed);
    try testing.expectEqual(@as(usize, 3), res.items.len);
    try testing.expectEqualStrings("vec:t:ok1", res.items[0].key);
    try testing.expectEqualStrings("vec:t:ok2", res.items[1].key);
    try testing.expectEqualStrings("vec:t:ok3", res.items[2].key);
    // Shared deadline (250ms) must bound total latency well below per-peer 2000ms timeout.
    try testing.expect(elapsed_ms < 700);
}

test "Cluster.scatterVsearch: single-target inline fallback and top_k truncation leak check" {
    if (comptime builtin.os.tag != .linux or builtin.single_threaded) return error.SkipZigTest;
    const testing = std.testing;

    const ip = [4]u8{ 127, 0, 0, 12 };
    var stop = std.atomic.Value(bool).init(false);
    var peer = MockScatterPeer{
        .listener = try core.compat.net.Address.initIp4(ip, 0).listen(.{ .reuse_address = true }),
        .delay_ms = 0,
        .reply_json = "[{\"k\":\"vec:t:a\",\"s\":0.9,\"ts\":1},{\"k\":\"vec:t:b\",\"s\":0.7,\"ts\":2},{\"k\":\"vec:t:c\",\"s\":0.5,\"ts\":3}]",
        .stop = &stop,
    };
    defer peer.listener.deinit();
    const port = peer.listener.getPort();

    const th = try std.Thread.spawn(core.compat.thread_start, MockScatterPeer.run, .{&peer});
    defer {
        stop.store(true, .release);
        th.join();
    }

    var store = try Store.init(testing.allocator, core.config.Config{ .persistence = .none });
    defer store.deinit();
    var event_bus = EventBus.init(testing.allocator);
    defer event_bus.deinit();
    var cluster = Cluster.init(testing.allocator, &store, &event_bus, .{
        .peer_port = port,
        .config_dir = "/tmp/wormdb-scatter-test-single",
        .open_mode = true,
    });
    defer cluster.deinit();

    try addTestAlivePeer(&cluster, 50, ip);

    const query = [_]f32{ 1.0, 0.0, 0.0, 0.0 };
    const res = try cluster.scatterVsearch(testing.allocator, &query, .{
        .top_k = 2,
        .namespace = "vec:t:",
        .metric = "cosine",
        .decay = 0.0,
        .mode = "auto",
        .decay_tau_hours = 168.0,
    });
    defer {
        for (res.items) |it| testing.allocator.free(it.key);
        testing.allocator.free(res.items);
    }

    try testing.expectEqual(@as(usize, 1), res.peers_queried);
    try testing.expectEqual(@as(usize, 0), res.peers_failed);
    try testing.expectEqual(@as(usize, 2), res.items.len);
    try testing.expectEqualStrings("vec:t:a", res.items[0].key);
    try testing.expectEqualStrings("vec:t:b", res.items[1].key);
}

