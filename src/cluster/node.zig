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

const PEER_CONNECT_TIMEOUT_MS: u32 = 2000;
const PEER_QUEUE_MAX_ENTRIES: usize = 4096;
/// 32 MiB byte budget per peer queue: comfortably accommodates a ~9 MiB
/// `VRABITQ_INSTALL` frame plus subsequent `bq:*` SET frames while bounding
/// per-peer heap usage.
const PEER_QUEUE_MAX_BYTES: usize = 32 * 1024 * 1024;

const AllocBufWriter = struct {
    allocator: std.mem.Allocator,
    list: std.ArrayListUnmanaged(u8) = .empty,

    pub fn writeAll(self: *AllocBufWriter, data: []const u8) !void {
        try self.list.appendSlice(self.allocator, data);
    }

    pub fn deinit(self: *AllocBufWriter) void {
        self.list.deinit(self.allocator);
    }
};

const FrameAuth = union(enum) {
    unrestricted,
    authenticated_only,
    single_key: []u8,
    multi_key: [][]u8,

    fn byteSize(self: *const FrameAuth) usize {
        return switch (self.*) {
            .unrestricted, .authenticated_only => 0,
            .single_key => |k| k.len,
            .multi_key => |ks| blk: {
                var total: usize = 0;
                for (ks) |k| total += k.len;
                break :blk total;
            },
        };
    }

    fn deinit(self: *FrameAuth, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .unrestricted, .authenticated_only => {},
            .single_key => |k| allocator.free(k),
            .multi_key => |ks| {
                for (ks) |k| allocator.free(k);
                allocator.free(ks);
            },
        }
    }
};

const FrameAuthSpec = union(enum) {
    unrestricted,
    authenticated_only,
    single_key: []const u8,
    multi_items: []const Command.VbulkinsertParams.BulkItem,

    fn byteSize(self: FrameAuthSpec, enforce_auth: bool) usize {
        if (!enforce_auth) return 0;
        return switch (self) {
            .unrestricted, .authenticated_only => 0,
            .single_key => |k| k.len,
            .multi_items => |items| blk: {
                var total: usize = 0;
                for (items) |it| total += it.key.len;
                break :blk total;
            },
        };
    }

    fn clone(self: FrameAuthSpec, allocator: std.mem.Allocator, enforce_auth: bool) !FrameAuth {
        if (!enforce_auth) return .unrestricted;
        return switch (self) {
            .unrestricted => .unrestricted,
            .authenticated_only => .authenticated_only,
            .single_key => |k| .{ .single_key = try allocator.dupe(u8, k) },
            .multi_items => |items| blk: {
                const keys = try allocator.alloc([]u8, items.len);
                var initialized: usize = 0;
                errdefer {
                    for (keys[0..initialized]) |k| allocator.free(k);
                    allocator.free(keys);
                }
                for (items, 0..) |it, i| {
                    keys[i] = try allocator.dupe(u8, it.key);
                    initialized += 1;
                }
                break :blk .{ .multi_key = keys };
            },
        };
    }
};

const QueuedFrame = struct {
    wire_bytes: []u8,
    auth: FrameAuth,

    fn byteSize(self: *const QueuedFrame) usize {
        return self.wire_bytes.len + self.auth.byteSize();
    }

    fn deinit(self: *QueuedFrame, allocator: std.mem.Allocator) void {
        allocator.free(self.wire_bytes);
        self.auth.deinit(allocator);
    }
};

/// Bounded FIFO ring buffer of pre-encoded WormWire frames for one peer.
const PeerQueue = struct {
    buf: []QueuedFrame = &.{},
    head: usize = 0,
    len: usize = 0,
    bytes: usize = 0,

    fn push(self: *PeerQueue, allocator: std.mem.Allocator, frame: QueuedFrame) !void {
        if (self.len == self.buf.len) {
            const new_cap: usize = if (self.buf.len == 0) 16 else self.buf.len * 2;
            const new_buf = try allocator.alloc(QueuedFrame, new_cap);
            for (0..self.len) |i| {
                new_buf[i] = self.buf[(self.head + i) % self.buf.len];
            }
            if (self.buf.len > 0) allocator.free(self.buf);
            self.buf = new_buf;
            self.head = 0;
        }
        const tail = (self.head + self.len) % self.buf.len;
        self.buf[tail] = frame;
        self.len += 1;
        self.bytes += frame.byteSize();
    }

    fn pop(self: *PeerQueue) ?QueuedFrame {
        if (self.len == 0) return null;
        const frame = self.buf[self.head];
        self.head = (self.head + 1) % self.buf.len;
        self.len -= 1;
        self.bytes -= frame.byteSize();
        return frame;
    }

    fn clear(self: *PeerQueue, allocator: std.mem.Allocator) void {
        for (0..self.len) |i| {
            var frame = self.buf[(self.head + i) % self.buf.len];
            frame.deinit(allocator);
        }
        self.head = 0;
        self.len = 0;
        self.bytes = 0;
    }

    fn deinit(self: *PeerQueue, allocator: std.mem.Allocator) void {
        self.clear(allocator);
        if (self.buf.len > 0) {
            allocator.free(self.buf);
            self.buf = &.{};
        }
    }
};

/// A heap-allocated persistent WormWire TCP connection and background worker
/// for a single peer WormDB node.
///
/// Lock hierarchy:
///   - `Cluster.mutex` -> `PeerConnection.mutex` (metadata/enqueue only).
///   - Neither `Cluster.mutex` nor `PeerConnection.mutex` is ever held across
///     TCP connects, handshakes, anti-entropy sync, or socket I/O.
///   - `stream`, `session`, `secure`, and `last_connect_attempt_ns` are owned
///     exclusively by the peer's worker thread while it is running.
const PeerConnection = struct {
    cluster: *Cluster,
    mesh_ip: [4]u8,

    // ── Shared in-memory state guarded by `mutex` ──
    mutex: core.compat.Mutex = .{},
    /// Real network IP of the peer (from SWIM endpoint exchange).
    /// Used for replication connections instead of mesh IP when available,
    /// since WireGuard tunnels may not be functional (e.g. Docker).
    real_addr: ?[4]u8,
    /// Set when a new connection is established or the queue overflows.
    /// Consumed by the peer worker to trigger anti-entropy sync before
    /// draining subsequent queued frames.
    needs_sync: bool,
    /// Set by onPeerDead, cleared by onPeerJoin. Prevents connect attempts
    /// to unreachable peers.
    is_dead: bool,
    disconnect_requested: bool = false,
    reset_backoff: bool = false,
    stop_requested: bool = false,
    connected: bool = false,
    authenticated_org: ?org_trust.PeerOrg = null,
    active_fd: ?std.posix.fd_t = null,
    probe_fd: ?std.posix.fd_t = null,
    root_sync: RootSyncState,
    root_sync_last_ms: u64,
    root_sync_missing_ranges: usize,
    queue: PeerQueue = .{},
    max_queue_entries: usize = PEER_QUEUE_MAX_ENTRIES,
    max_queue_bytes: usize = PEER_QUEUE_MAX_BYTES,

    // ── Worker wake & cooperative cancellation ──
    wake_futex: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    stop_atomic: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    // ── Worker-thread-exclusive connection state ──
    stream: ?core.compat.net.Stream = null,
    last_connect_attempt_ns: i128 = 0,
    /// Set by a completed W3 handshake: the peer's proven org + session keys.
    /// Null on a legacy (WR) link. Under enforcement a peer without a session
    /// receives nothing (see `Cluster.peerMayReceive`).
    session: ?org_trust.PeerSession = null,
    /// Cipher state for the W3 link; every frame on `stream` goes through it.
    secure: ?secure_channel.SecureStream = null,

    // ── Worker thread handle (guarded by Cluster.mutex) ──
    worker_thread: ?std.Thread = null,

    fn init(cluster: *Cluster, mesh_ip: [4]u8, real_addr: ?[4]u8) PeerConnection {
        return .{
            .cluster = cluster,
            .mesh_ip = mesh_ip,
            .real_addr = real_addr,
            .needs_sync = true,
            .is_dead = false,
            .root_sync = .unknown,
            .root_sync_last_ms = 0,
            .root_sync_missing_ranges = 0,
        };
    }

    /// Clean up all resources. Caller must have already stopped and joined `worker_thread`.
    fn deinit(self: *PeerConnection, allocator: std.mem.Allocator) void {
        self.disconnectWorker();
        self.queue.deinit(allocator);
    }

    fn wakeLocked(self: *PeerConnection) void {
        _ = self.wake_futex.fetchAdd(1, .release);
        core.compat.Futex.wake(&self.wake_futex, 1);
    }

    fn enqueueFrame(
        self: *PeerConnection,
        wire_bytes: []const u8,
        auth_spec: FrameAuthSpec,
        require_connected_and_auth: bool,
    ) bool {
        const enforce_auth = if (self.cluster.config.org_trust) |t| t.enforce else false;
        const estimated_bytes = wire_bytes.len + auth_spec.byteSize(enforce_auth);

        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.stop_requested) return false;
        if (self.is_dead) {
            self.needs_sync = true;
            return false;
        }
        if (require_connected_and_auth) {
            if (!self.connected) {
                self.wakeLocked();
                return false;
            }
            if (enforce_auth and self.authenticated_org == null) {
                return false;
            }
        }

        if (self.queue.len >= self.max_queue_entries or
            self.queue.bytes + estimated_bytes > self.max_queue_bytes)
        {
            self.queue.clear(self.cluster.allocator);
            self.needs_sync = true;
            self.wakeLocked();
            return false;
        }

        const owned_wire = self.cluster.allocator.dupe(u8, wire_bytes) catch {
            self.queue.clear(self.cluster.allocator);
            self.needs_sync = true;
            self.wakeLocked();
            return false;
        };
        const owned_auth = auth_spec.clone(self.cluster.allocator, enforce_auth) catch {
            self.cluster.allocator.free(owned_wire);
            self.queue.clear(self.cluster.allocator);
            self.needs_sync = true;
            self.wakeLocked();
            return false;
        };
        var frame = QueuedFrame{
            .wire_bytes = owned_wire,
            .auth = owned_auth,
        };
        self.queue.push(self.cluster.allocator, frame) catch {
            frame.deinit(self.cluster.allocator);
            self.queue.clear(self.cluster.allocator);
            self.needs_sync = true;
            self.wakeLocked();
            return false;
        };
        self.wakeLocked();
        return true;
    }

    fn popFrame(self: *PeerConnection) ?QueuedFrame {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.queue.pop();
    }

    fn dropQueueAndMarkSync(self: *PeerConnection) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.queue.clear(self.cluster.allocator);
        self.needs_sync = true;
    }

    /// Connect to `target_ip` from the peer worker thread without holding any mutex.
    /// Returns true if a network connect attempt was performed.
    fn connectWorker(self: *PeerConnection, target_ip: [4]u8) bool {
        if (self.stream != null) return false;

        var reset_backoff = false;
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.is_dead or self.stop_requested) return false;
            reset_backoff = self.reset_backoff;
            self.reset_backoff = false;
        }

        if (reset_backoff) self.last_connect_attempt_ns = 0;

        const port = self.cluster.config.peer_port;
        const now = core.compat.nowNs();
        if (self.last_connect_attempt_ns != 0 and now - self.last_connect_attempt_ns < 2_000_000_000) return false;
        self.last_connect_attempt_ns = now;

        const addr = core.compat.net.Address.initIp4(target_ip, port);
        var stream_mut = core.compat.net.tcpConnectToAddressTimeout(
            addr,
            PEER_CONNECT_TIMEOUT_MS,
            &self.stop_atomic,
        ) catch return true;

        // Set send/recv timeouts so writeAll/handshake to dead peers times out
        // in 2s instead of blocking for 30+ seconds.
        if (comptime builtin.os.tag == .linux) {
            const timeval = std.posix.timeval{ .sec = 2, .usec = 0 };
            std.posix.setsockopt(stream_mut.getHandle(), std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&timeval)) catch {};
            std.posix.setsockopt(stream_mut.getHandle(), std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&timeval)) catch {};
        }

        // Publish active_fd before handshake so shutdown/onPeerDead can interrupt
        // a stalled handshake without racing with close().
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.stop_requested or self.is_dead or self.disconnect_requested) {
                stream_mut.close();
                return true;
            }
            self.active_fd = stream_mut.getHandle();
        }

        const session = self.cluster.replOutboundHandshake(&stream_mut) catch |err| {
            {
                self.mutex.lock();
                self.active_fd = null;
                self.mutex.unlock();
            }
            std.log.warn("cluster: replication handshake to {d}.{d}.{d}.{d}:{d} failed: {s}", .{
                target_ip[0], target_ip[1], target_ip[2], target_ip[3], port, @errorName(err),
            });
            stream_mut.close();
            return true;
        };

        self.stream = stream_mut;
        self.session = session;
        if (session) |sess| self.secure = secure_channel.SecureStream.init(self.cluster.allocator, sess.keys);

        {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.connected = true;
            self.authenticated_org = if (session) |sess| sess.org else null;
            self.needs_sync = true;
        }

        std.log.info("cluster: connected to peer {d}.{d}.{d}.{d}:{d}", .{
            target_ip[0], target_ip[1], target_ip[2], target_ip[3], port,
        });
        return true;
    }

    fn disconnectWorker(self: *PeerConnection) void {
        {
            self.mutex.lock();
            self.active_fd = null;
            self.connected = false;
            self.authenticated_org = null;
            self.mutex.unlock();
        }
        if (self.secure) |*sec| sec.deinit();
        self.secure = null;
        if (self.session) |*sess| sess.keys.wipe();
        self.session = null;
        if (self.stream) |*s| {
            s.close();
            self.stream = null;
        }
    }

    fn sendRawFrameWorker(self: *PeerConnection, frame_bytes: []const u8) bool {
        if (self.stream == null) return false;
        if (self.secure) |*sec| {
            var bound = sec.bind(&self.stream.?);
            bound.writeAll(frame_bytes) catch {
                self.disconnectWorker();
                return false;
            };
            bound.flush() catch {
                self.disconnectWorker();
                return false;
            };
            return true;
        }
        self.stream.?.writeAll(frame_bytes) catch {
            self.disconnectWorker();
            return false;
        };
        return true;
    }

    fn sendCommand(self: *PeerConnection, cmd: Command) bool {
        if (self.stream == null) return false;
        if (self.secure) |*sec| {
            // W3 link: the frame is sealed into encrypted records and flushed
            // as one message.
            var bound = sec.bind(&self.stream.?);
            wire.writeCommand(&bound, cmd) catch {
                self.disconnectWorker();
                return false;
            };
            bound.flush() catch {
                self.disconnectWorker();
                return false;
            };
            return true;
        }
        wire.writeCommand(&self.stream.?, cmd) catch {
            self.disconnectWorker();
            return false;
        };
        return true;
    }

    fn workerLoop(self: *PeerConnection) void {
        while (true) {
            var should_stop = false;
            var should_disconnect = false;
            var is_dead = false;
            var needs_sync = false;
            var has_queued = false;
            var target_ip: [4]u8 = self.mesh_ip;
            var wake_seq: u32 = 0;

            {
                self.mutex.lock();
                defer self.mutex.unlock();
                should_stop = self.stop_requested;
                should_disconnect = self.disconnect_requested;
                if (should_disconnect) self.disconnect_requested = false;
                is_dead = self.is_dead;
                needs_sync = self.needs_sync;
                has_queued = self.queue.len > 0;
                target_ip = self.real_addr orelse self.mesh_ip;
                wake_seq = self.wake_futex.load(.acquire);
            }

            if (should_stop) {
                self.disconnectWorker();
                return;
            }

            if (should_disconnect or is_dead) {
                self.disconnectWorker();
                if (is_dead) {
                    core.compat.Futex.timedWait(&self.wake_futex, wake_seq, 250_000_000);
                    continue;
                }
            }

            if (self.stream == null) {
                if (needs_sync or has_queued) {
                    _ = self.connectWorker(target_ip);
                    if (self.stream == null) {
                        core.compat.Futex.timedWait(&self.wake_futex, wake_seq, 250_000_000);
                        continue;
                    }
                } else {
                    core.compat.Futex.timedWait(&self.wake_futex, wake_seq, 250_000_000);
                    continue;
                }
            }

            // Consume needs_sync and run anti-entropy BEFORE draining queued frames.
            {
                self.mutex.lock();
                needs_sync = self.needs_sync;
                if (needs_sync) self.needs_sync = false;
                target_ip = self.real_addr orelse self.mesh_ip;
                self.mutex.unlock();
            }
            if (needs_sync and self.stream != null) {
                self.cluster.runAntiEntropyForPeer(self, target_ip);
                continue;
            }

            if (self.popFrame()) |frame_val| {
                var frame = frame_val;
                defer frame.deinit(self.cluster.allocator);

                if (self.cluster.frameAuthorizedForPeer(self, &frame.auth)) {
                    if (!self.sendRawFrameWorker(frame.wire_bytes)) {
                        self.dropQueueAndMarkSync();
                    }
                }
                continue;
            }

            // Queue is empty — re-check state under mutex and capture wake_seq
            // before parking on futex so no enqueue/stop signal can be missed.
            var park_seq: u32 = 0;
            var should_park = false;
            {
                self.mutex.lock();
                defer self.mutex.unlock();
                if (!self.stop_requested and !self.disconnect_requested and !self.needs_sync and self.queue.len == 0) {
                    park_seq = self.wake_futex.load(.acquire);
                    should_park = true;
                }
            }
            if (should_park) {
                core.compat.Futex.timedWait(&self.wake_futex, park_seq, 250_000_000);
            }
        }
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

    // Active WormWire replication workers (keyed by mesh IP, heap-allocated so
    // map growth never invalidates worker pointers).
    peers: std.AutoHashMap([4]u8, *PeerConnection),
    mutex: core.compat.Mutex,

    // Discovery thread
    discovery_thread: ?std.Thread,
    running: std.atomic.Value(bool),
    shutting_down: std.atomic.Value(bool),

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
            .peers = std.AutoHashMap([4]u8, *PeerConnection).init(allocator),
            .mutex = .{},
            .discovery_thread = null,
            .running = std.atomic.Value(bool).init(false),
            .shutting_down = std.atomic.Value(bool).init(false),
            .presence_cache = std.AutoHashMap([32]u8, Membership.PeerState).init(allocator),
            .last_presence_poll_ns = 0,
        };
    }

    pub fn deinit(self: *Cluster) void {
        self.shutting_down.store(true, .release);
        self.stop();
        var iter = self.peers.iterator();
        while (iter.next()) |entry| {
            const peer = entry.value_ptr.*;
            peer.deinit(self.allocator);
            self.allocator.destroy(peer);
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
        if (self.running.load(.acquire)) {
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

        // Always stop and join all peer workers (including peers created before
        // or without `start()`, e.g. in tests) before sockets/state are freed.
        self.stopAllPeerWorkers();
    }

    fn stopAllPeerWorkers(self: *Cluster) void {
        var threads: std.ArrayListUnmanaged(std.Thread) = .empty;
        defer threads.deinit(self.allocator);

        {
            self.mutex.lock();
            defer self.mutex.unlock();

            var iter = self.peers.iterator();
            while (iter.next()) |entry| {
                const peer = entry.value_ptr.*;
                peer.stop_atomic.store(true, .release);
                {
                    peer.mutex.lock();
                    peer.stop_requested = true;
                    if (peer.active_fd) |fd| core.compat.shutdownFd(fd);
                    if (peer.probe_fd) |fd| core.compat.shutdownFd(fd);
                    peer.wakeLocked();
                    peer.mutex.unlock();
                }
                if (peer.worker_thread) |t| {
                    peer.worker_thread = null;
                    threads.append(self.allocator, t) catch {
                        // OOM fallback: must still join before returning.
                        self.mutex.unlock();
                        t.join();
                        self.mutex.lock();
                    };
                }
            }
        }

        for (threads.items) |t| t.join();
    }

    /// Create a heap-allocated `PeerConnection` and spawn its background worker.
    /// Caller must hold `self.mutex`.
    fn createPeerLocked(self: *Cluster, mesh_ip: [4]u8, real_addr: ?[4]u8) ?*PeerConnection {
        const peer = self.allocator.create(PeerConnection) catch return null;
        peer.* = PeerConnection.init(self, mesh_ip, real_addr);
        self.peers.put(mesh_ip, peer) catch {
            self.allocator.destroy(peer);
            return null;
        };
        if (!self.shutting_down.load(.acquire)) {
            peer.worker_thread = std.Thread.spawn(core.compat.thread_start, PeerConnection.workerLoop, .{peer}) catch |err| blk: {
                std.log.err("cluster: failed to spawn peer worker: {s}", .{@errorName(err)});
                break :blk null;
            };
        }
        return peer;
    }

    const SwimPeerInfo = struct {
        mesh_ip: [4]u8,
        real_addr: ?[4]u8,
    };

    /// Reconcile alive SWIM peers into `self.peers` and snapshot the current
    /// list of `*PeerConnection` handles without holding any lock across I/O.
    fn snapshotPeersAfterReconcile(
        self: *Cluster,
        out: *std.ArrayListUnmanaged(*PeerConnection),
    ) void {
        var swim_alive: std.ArrayListUnmanaged(SwimPeerInfo) = .empty;
        defer swim_alive.deinit(self.allocator);
        {
            const zio = core.compat.io();
            self.membership.lock.lockSharedUncancelable(zio);
            defer self.membership.lock.unlockShared(zio);
            var swim_iter = self.membership.peers.iterator();
            while (swim_iter.next()) |swim_entry| {
                const swim_peer = swim_entry.value_ptr;
                if (swim_peer.state != .alive) continue;
                const real_addr: ?[4]u8 = if (swim_peer.gossip_endpoint) |ep| ep.addr else null;
                swim_alive.append(self.allocator, .{
                    .mesh_ip = swim_peer.mesh_ip,
                    .real_addr = real_addr,
                }) catch break;
            }
        }

        self.mutex.lock();
        defer self.mutex.unlock();

        for (swim_alive.items) |sp| {
            if (self.peers.get(sp.mesh_ip)) |pc| {
                var resurrected = false;
                {
                    pc.mutex.lock();
                    if (pc.is_dead) {
                        pc.is_dead = false;
                        pc.needs_sync = true;
                        pc.reset_backoff = true;
                        if (sp.real_addr != null) pc.real_addr = sp.real_addr;
                        pc.wakeLocked();
                        resurrected = true;
                    }
                    pc.mutex.unlock();
                }
                if (resurrected) {
                    var ip_buf: [15]u8 = undefined;
                    const ip_str = WgIp.formatIp(sp.mesh_ip, &ip_buf);
                    std.log.info("cluster: peer alive again {s}", .{ip_str});
                }
            } else {
                if (self.createPeerLocked(sp.mesh_ip, sp.real_addr) != null) {
                    var ip_buf: [15]u8 = undefined;
                    const ip_str = WgIp.formatIp(sp.mesh_ip, &ip_buf);
                    std.log.info("cluster: discovered peer from SWIM {s}", .{ip_str});
                }
            }
        }

        out.ensureUnusedCapacity(self.allocator, self.peers.count()) catch return;
        var iter = self.peers.iterator();
        while (iter.next()) |entry| {
            out.appendAssumeCapacity(entry.value_ptr.*);
        }
    }

    /// Run root anti-entropy (falling back to chunked shard-snapshot full sync)
    /// for one peer. Executes exclusively on that peer's worker thread with no
    /// `Cluster.mutex`, `shard.mutex`, or `NamespaceIndex.lock` held across I/O.
    fn runAntiEntropyForPeer(self: *Cluster, peer: *PeerConnection, target_ip: [4]u8) void {
        if (peer.stream == null or peer.stop_atomic.load(.acquire)) return;

        self.refreshDynamicTrust();
        var ip_buf: [15]u8 = undefined;
        const ip_str = WgIp.formatIp(peer.mesh_ip, &ip_buf);
        std.log.info("cluster: anti-entropy sync starting for {s}", .{ip_str});

        var reg_snap = self.snapshotVectorRegistry();
        defer reg_snap.deinit(self.allocator);

        if (self.tryRootAntiEntropy(peer, target_ip, reg_snap.items)) |result| {
            switch (result) {
                .healthy => {
                    std.log.info("cluster: root sync healthy for {s}; full sync skipped", .{ip_str});
                    return;
                },
                .repaired => |stats| {
                    std.log.info("cluster: root sync repaired {s} — {d} SET, {d} VINSERT, {d} bq-skipped", .{
                        ip_str,
                        stats.synced_set,
                        stats.synced_vinsert,
                        stats.skipped_bq,
                    });
                    return;
                },
                .fallback => {},
            }
        } else |err| {
            std.log.debug("cluster: root sync probe failed for {s}: {s}", .{ ip_str, @errorName(err) });
        }

        if (peer.stream == null or peer.stop_atomic.load(.acquire)) return;

        const stats = self.fullSyncToPeer(peer, reg_snap.items);
        std.log.info("cluster: sync to {s} — {d} SET, {d} VINSERT, {d} bq-skipped", .{
            ip_str,
            stats.synced_set,
            stats.synced_vinsert,
            stats.skipped_bq,
        });
    }

    /// Chunked full-state sync: snapshots one store shard at a time, releasing
    /// `shard.mutex` before any socket sends.
    fn fullSyncToPeer(self: *Cluster, peer: *PeerConnection, reg_snap: []const RegSnap) SyncStats {
        var stats: SyncStats = .{};
        var chunk: std.ArrayListUnmanaged(Store.SnapshotEntry) = .empty;
        defer chunk.deinit(self.allocator);

        for (0..Store.shardCount()) |shard_idx| {
            if (peer.stream == null or peer.stop_atomic.load(.acquire)) break;

            chunk.clearRetainingCapacity();
            self.store.snapshotShard(shard_idx, self.allocator, &chunk) catch |err| {
                std.log.warn("cluster: shard {d} snapshot failed during full sync: {s}", .{ shard_idx, @errorName(err) });
                peer.dropQueueAndMarkSync();
                break;
            };
            defer Store.freeSnapshotEntries(self.allocator, chunk.items);

            for (chunk.items) |entry| {
                if (peer.stream == null or peer.stop_atomic.load(.acquire)) break;
                self.sendStoreEntryToPeer(peer, reg_snap, entry.key, entry.value, entry.is_worm, &stats);
            }
        }

        return stats;
    }

    fn frameAuthorizedForPeer(self: *const Cluster, peer: *const PeerConnection, auth: *const FrameAuth) bool {
        return switch (auth.*) {
            .unrestricted => true,
            .authenticated_only => self.peerAuthenticated(peer),
            .single_key => |k| self.peerMayReceive(peer, k, true),
            .multi_key => |ks| blk: {
                for (ks) |k| {
                    if (!self.peerMayReceive(peer, k, true)) break :blk false;
                }
                break :blk true;
            },
        };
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
        // Outbound scope: a foreign-org peer only receives keys its grants cover.
        if (!self.peerMayReceive(peer, key, false)) return;
        const BQ_PREFIX = "bq:";
        if (std.mem.startsWith(u8, key, BQ_PREFIX)) {
            const stripped = key[BQ_PREFIX.len..];
            if (matchNamespace(reg_snap, stripped) != null) {
                stats.skipped_bq += 1;
                return;
            }
        }

        // Snapshot vector metadata under `r.idx.lock` and release the lock
        // BEFORE performing any network send.
        var vinsert_meta: ?struct {
            namespace: []const u8,
            metric: []const u8,
            timestamp: u64,
        } = null;
        if (matchNamespace(reg_snap, key)) |r| {
            r.idx.lock.lockShared();
            defer r.idx.lock.unlockShared();

            if (r.idx.nodeIdFor(key)) |node_id| {
                vinsert_meta = .{
                    .namespace = r.prefix,
                    .metric = r.idx.metric.name(),
                    .timestamp = r.idx.timestamps.items[node_id],
                };
            }
        }

        if (vinsert_meta) |meta| {
            if (peer.sendCommand(.{ .vinsert = .{
                .key = key,
                .vector = value,
                .worm = is_worm,
                .namespace = meta.namespace,
                .metric = meta.metric,
                .timestamp = meta.timestamp,
            } })) {
                stats.synced_vinsert += 1;
            }
            return;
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
        target_ip: [4]u8,
        reg_snap: []const RegSnap,
    ) !RootAntiEntropyResult {
        const prefix = "";
        const local = try prefix_root.compute(self.allocator, self.store, prefix, 0);
        const remote = try self.requestPeerPrefixRoot(peer, target_ip, prefix, 0);
        const now_ms: u64 = @intCast(core.compat.nowMs());

        if (local.entry_count == remote.entry_count and std.mem.eql(u8, local.root[0..], remote.root[0..])) {
            peer.mutex.lock();
            peer.root_sync = .healthy;
            peer.root_sync_last_ms = now_ms;
            peer.root_sync_missing_ranges = 0;
            peer.mutex.unlock();
            return .healthy;
        }

        if (remote.entry_count < local.entry_count) {
            const local_prefix = try prefix_root.computeFirstN(self.allocator, self.store, prefix, remote.entry_count);
            if (std.mem.eql(u8, local_prefix.root[0..], remote.root[0..])) {
                const results = try self.store.scanPrefixFirst(prefix, 0, self.allocator);
                defer freeScanResults(self.allocator, results);
                if (remote.entry_count > results.len) {
                    peer.mutex.lock();
                    peer.root_sync = .unknown;
                    peer.root_sync_last_ms = now_ms;
                    peer.root_sync_missing_ranges = 0;
                    peer.mutex.unlock();
                    return .fallback;
                }

                var stats: SyncStats = .{};
                for (results[remote.entry_count..]) |r| {
                    if (peer.stream == null or peer.stop_atomic.load(.acquire)) break;
                    self.sendStoreEntryToPeer(peer, reg_snap, r.key, r.value, r.is_worm, &stats);
                }

                peer.mutex.lock();
                peer.root_sync = .behind;
                peer.root_sync_last_ms = now_ms;
                peer.root_sync_missing_ranges = 1;
                peer.mutex.unlock();
                return RootAntiEntropyResult{ .repaired = stats };
            }
        }

        const state: RootSyncState = if (remote.entry_count > local.entry_count) .ahead else .diverged;
        peer.mutex.lock();
        peer.root_sync = state;
        peer.root_sync_last_ms = now_ms;
        peer.root_sync_missing_ranges = if (state == .diverged) 1 else 0;
        peer.mutex.unlock();
        return .fallback;
    }

    const PeerRootSummary = struct {
        entry_count: usize,
        root: prefix_root.Hash,
    };

    fn requestPeerPrefixRoot(
        self: *Cluster,
        peer: *PeerConnection,
        target_ip: [4]u8,
        prefix: []const u8,
        first_limit: usize,
    ) !PeerRootSummary {
        const addr = core.compat.net.Address.initIp4(target_ip, self.config.peer_port);
        var stream = try core.compat.net.tcpConnectToAddressTimeout(
            addr,
            PEER_CONNECT_TIMEOUT_MS,
            &peer.stop_atomic,
        );
        defer stream.close();

        {
            peer.mutex.lock();
            defer peer.mutex.unlock();
            if (peer.stop_requested or peer.is_dead) return error.Canceled;
            peer.probe_fd = stream.getHandle();
        }
        defer {
            peer.mutex.lock();
            peer.probe_fd = null;
            peer.mutex.unlock();
        }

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

    /// Scatter a vector search to alive peers as `EXEC vsearch_local_raw`
    /// sub-queries over one-shot replication connections, and gather the
    /// per-peer top-K lists into a deduplicated global candidate set.
    ///
    /// v1 queries peers SEQUENTIALLY (same shape as requestPeerPrefixRoot);
    /// parallel fan-out is a later optimization. Each connection is bounded
    /// by 2s send/receive timeouts (Linux; other platforms rely on the OS
    /// defaults — clustering is Linux-only in practice), so worst case is
    /// ~2s × peers, capped by `max_peers`.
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
                if (self.peers.get(mip)) |pc| {
                    pc.mutex.lock();
                    const dead = pc.is_dead;
                    const real = pc.real_addr;
                    pc.mutex.unlock();
                    if (dead) continue;
                    try targets.append(allocator, real orelse mip);
                } else {
                    try targets.append(allocator, mip);
                }
            }
        }

        // 3. Encode the query once: standard base64 of the raw f32 bytes
        //    (little-endian on every supported target).
        const query_bytes = std.mem.sliceAsBytes(query);
        const b64_len = std.base64.standard.Encoder.calcSize(query_bytes.len);
        const query_b64 = try allocator.alloc(u8, b64_len);
        _ = std.base64.standard.Encoder.encode(query_b64, query_bytes);

        // 4. Sequential fan-out; merge with dedup-by-key keeping the max
        //    score. Keys are globally replicated, so most collide — the
        //    dedup is what turns N per-node top-Ks into one global top-K.
        var index = std.StringHashMap(usize).init(allocator);
        defer index.deinit();
        var items: std.ArrayListUnmanaged(ScatterItem) = .empty;
        defer items.deinit(allocator);

        var failed: usize = 0;
        for (targets.items) |ip| {
            const payload = self.queryPeerVsearchLocalRaw(allocator, ip, query_b64, params) catch {
                failed += 1;
                continue;
            };
            mergeScatterPayload(allocator, payload, &index, &items) catch {
                failed += 1;
                continue;
            };
        }

        // 5. Global order + cap. Per-peer k == global k is provably
        //    sufficient: the global top-K is a subset of the union of
        //    per-node top-Ks.
        std.sort.heap(ScatterItem, items.items, {}, struct {
            fn greater(_: void, a: ScatterItem, b: ScatterItem) bool {
                return a.score > b.score;
            }
        }.greater);
        const n = @min(items.items.len, params.top_k);
        const out = try allocator.dupe(ScatterItem, items.items[0..n]);

        return .{
            .items = out,
            .peers_queried = targets.items.len,
            .peers_failed = failed,
        };
    }

    /// One-shot `EXEC vsearch_local_raw` against a single peer. Mirrors
    /// requestPeerPrefixRoot exactly: fresh TCP connection, 2s SND/RCV
    /// timeouts (Linux), the #63 outbound handshake (W2 org challenge when
    /// a node cert is configured, legacy WR otherwise), one WormWire exec
    /// frame, one response. Returns the peer's JSON payload (owned by
    /// `allocator`).
    fn queryPeerVsearchLocalRaw(
        self: *Cluster,
        allocator: std.mem.Allocator,
        ip: [4]u8,
        query_b64: []const u8,
        params: ScatterParams,
    ) ![]const u8 {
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
                try items.append(allocator, .{ .key = key_copy, .score = score, .timestamp = ts });
                try index.put(key_copy, items.items.len - 1);
            }
        }
    }

    /// Enqueue a pre-encoded WormWire command onto every non-dead peer's
    /// bounded FIFO queue without holding `Cluster.mutex` across I/O.
    fn enqueueToAllPeers(
        self: *Cluster,
        cmd: Command,
        auth_spec: FrameAuthSpec,
        require_connected_and_auth: bool,
    ) !usize {
        var peers_snap: std.ArrayListUnmanaged(*PeerConnection) = .empty;
        defer peers_snap.deinit(self.allocator);
        self.snapshotPeersAfterReconcile(&peers_snap);
        if (peers_snap.items.len == 0) return 0;

        var buf_writer = AllocBufWriter{ .allocator = self.allocator };
        defer buf_writer.deinit();
        try wire.writeCommand(&buf_writer, cmd);

        var enqueued: usize = 0;
        for (peers_snap.items) |peer| {
            if (peer.enqueueFrame(buf_writer.list.items, auth_spec, require_connected_and_auth)) {
                enqueued += 1;
            }
        }
        return enqueued;
    }

    /// Replicate a SET to all alive peers via WormWire (async per-peer queue).
    pub fn replicateWrite(self: *Cluster, key: []const u8, value: []const u8, is_worm: bool) !void {
        _ = try self.enqueueToAllPeers(
            .{ .set = .{ .key = key, .value = value, .worm = is_worm } },
            .{ .single_key = key },
            false,
        );
    }

    /// Replicate a VINSERT to all alive peers. Carries vector bytes +
    /// metric + origin timestamp so peers update store + BQ + HNSW as a
    /// single unit.
    pub fn replicateVinsert(
        self: *Cluster,
        params: Command.VinsertParams,
    ) !void {
        _ = try self.enqueueToAllPeers(
            .{ .vinsert = params },
            .{ .single_key = params.key },
            false,
        );
    }

    /// Replicate a VBULKINSERT to all alive peers. Best-effort — individual
    /// peer failures are swallowed so one stuck peer can't block writes.
    pub fn replicateVbulkinsert(
        self: *Cluster,
        params: Command.VbulkinsertParams,
    ) !void {
        _ = try self.enqueueToAllPeers(
            .{ .vbulkinsert = params },
            .{ .multi_items = params.items },
            false,
        );
    }

    /// Replicate a VDELETE to all alive peers.
    pub fn replicateVdelete(
        self: *Cluster,
        key: []const u8,
        namespace: []const u8,
    ) !void {
        _ = try self.enqueueToAllPeers(
            .{ .vdelete = .{ .key = key, .namespace = namespace } },
            .{ .single_key = key },
            false,
        );
    }

    /// Ask currently connected/alive peers to countersign an append-log
    /// checkpoint using their local cluster identity. The peer-side TCP
    /// replication handler only accepts this one EXEC over REPL_MAGIC.
    pub fn requestCheckpointWitnesses(
        self: *Cluster,
        log_id: []const u8,
        checkpoint_hash_hex: []const u8,
    ) !usize {
        var args = [_][]const u8{ log_id, checkpoint_hash_hex };
        return self.enqueueToAllPeers(
            .{ .exec = .{
                .procedure = "append_log_witness",
                .args = args[0..],
            } },
            .authenticated_only,
            true,
        );
    }

    /// Replicate a RaBitQ params install (centroid + rotation) to all
    /// alive peers. Issued by `EXEC vrabitq` *before* its re-encode pass
    /// streams the per-vector bq:* SETs, so peers have the params in
    /// hand when the encoded entries arrive on the same per-peer FIFO queue.
    pub fn replicateVrabitqInstall(
        self: *Cluster,
        params: Command.VrabitqInstallParams,
    ) !void {
        _ = try self.enqueueToAllPeers(
            .{ .vrabitq_install = params },
            .{ .single_key = params.namespace },
            false,
        );
    }

    /// Replicate a DEL to all alive peers via WormWire (async per-peer queue).
    pub fn replicateDelete(self: *Cluster, key: []const u8) !void {
        _ = try self.enqueueToAllPeers(
            .{ .delete = key },
            .{ .single_key = key },
            false,
        );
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
            const pc = entry.value_ptr.*;
            pc.mutex.lock();
            const last_ms = pc.root_sync_last_ms;
            pc.mutex.unlock();
            proof_last_verified_ms = @max(proof_last_verified_ms, last_ms);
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
        const PeerListSnap = struct {
            mesh_ip: [4]u8,
            state: Membership.PeerState,
            gossip_endpoint: ?messages.Endpoint,
        };
        var membership_snap: std.ArrayListUnmanaged(PeerListSnap) = .empty;
        defer membership_snap.deinit(allocator);
        {
            const zio = core.compat.io();
            self.membership.lock.lockSharedUncancelable(zio);
            defer self.membership.lock.unlockShared(zio);
            var iter = self.membership.peers.iterator();
            while (iter.next()) |entry| {
                const peer = entry.value_ptr;
                try membership_snap.append(allocator, .{
                    .mesh_ip = peer.mesh_ip,
                    .state = peer.state,
                    .gossip_endpoint = peer.gossip_endpoint,
                });
            }
        }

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

        for (membership_snap.items) |peer| {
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
            if (self.peers.get(peer.mesh_ip)) |pc| {
                pc.mutex.lock();
                const has_conn = pc.connected;
                const root_sync_name = pc.root_sync.name();
                const root_sync_last_ms = pc.root_sync_last_ms;
                const root_sync_missing = pc.root_sync_missing_ranges;
                pc.mutex.unlock();

                try buf.print(allocator, "wormwire={s}\n", .{if (has_conn) "connected" else "disconnected"});
                try buf.print(allocator, "root_sync={s}\n", .{root_sync_name});
                try buf.print(allocator, "root_sync_last_ms={d}\n", .{root_sync_last_ms});
                try buf.print(allocator, "root_sync_missing_ranges={d}\n", .{root_sync_missing});
            } else {
                try buf.appendSlice(allocator, "wormwire=disconnected\n");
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

        if (self.peers.get(peer_mesh_ip)) |conn| {
            // Peer returning after death — clear dead flag, update address, and wake worker.
            conn.mutex.lock();
            conn.is_dead = false;
            conn.needs_sync = true;
            conn.reset_backoff = true;
            conn.root_sync = .unknown;
            if (real_addr != null) conn.real_addr = real_addr;
            conn.wakeLocked();
            conn.mutex.unlock();
        } else {
            _ = self.createPeerLocked(peer_mesh_ip, real_addr);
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

        // Signal worker to disconnect but keep peer in the map — when it
        // rejoins and reconnects, needs_sync will trigger anti-entropy.
        if (self.peers.get(peer_mesh_ip)) |p| {
            p.mutex.lock();
            p.is_dead = true;
            p.disconnect_requested = true;
            p.reset_backoff = true;
            p.queue.clear(self.allocator);
            if (p.active_fd) |fd| core.compat.shutdownFd(fd);
            if (p.probe_fd) |fd| core.compat.shutdownFd(fd);
            p.wakeLocked();
            p.mutex.unlock();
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

        if (self.peers.get(peer_mesh_ip)) |conn| {
            conn.mutex.lock();
            conn.real_addr = endpoint.addr;
            conn.reset_backoff = true;
            conn.wakeLocked();
            conn.mutex.unlock();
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

// ── Unit & regression tests for async per-peer replication workers ──

test "async peer worker: stalled TCP peer does not block replicateWrite, status, or peerList" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const testing = std.testing;

    // Stalled TCP listener: accepts connections and never reads any bytes.
    const listen_addr = try core.compat.net.Address.parseIp("127.0.0.1", 0);
    var listener = try listen_addr.listen(.{ .reuse_address = true });
    defer listener.deinit();
    const port = listener.getPort();

    var store = try Store.init(testing.allocator, .{ .persistence = .none });
    defer store.deinit();
    var bus = EventBus.init(testing.allocator);
    defer bus.deinit();

    var cluster = Cluster.init(testing.allocator, &store, &bus, .{
        .peer_port = port,
        .config_dir = "/tmp/wormdb-test-nonexistent-stalled-peer",
    });
    defer cluster.deinit();

    // Register a peer pointing to our stalled listener.
    const mesh_ip = [4]u8{ 10, 99, 0, 2 };
    {
        cluster.mutex.lock();
        defer cluster.mutex.unlock();
        _ = cluster.createPeerLocked(mesh_ip, .{ 127, 0, 0, 1 }) orelse return error.OutOfMemory;
    }

    // Accept the worker's TCP connection in the background and stall without reading.
    var accepted_conn = try listener.accept();
    defer accepted_conn.stream.close();

    // Burst writes (large enough to fill kernel socket buffers if synchronous)
    // and verify every replicateWrite + status + peerList returns immediately.
    const payload = try testing.allocator.alloc(u8, 64 * 1024);
    defer testing.allocator.free(payload);
    @memset(payload, 'A');

    var max_write_ns: i128 = 0;
    for (0..64) |i| {
        var key_buf: [32]u8 = undefined;
        const key = try std.fmt.bufPrint(&key_buf, "stalled:k:{d}", .{i});
        const t0 = core.compat.nowNs();
        try cluster.replicateWrite(key, payload, false);
        const dt = core.compat.nowNs() - t0;
        if (dt > max_write_ns) max_write_ns = dt;
    }
    // Every replicateWrite must complete well under 50ms (never 2000ms socket timeout).
    try testing.expect(max_write_ns < 50_000_000);

    const t_status0 = core.compat.nowNs();
    const st = cluster.status();
    const dt_status = core.compat.nowNs() - t_status0;
    try testing.expectEqual(@as(usize, 1), st.connected_peers);
    try testing.expect(dt_status < 50_000_000);

    const t_list0 = core.compat.nowNs();
    const list_text = try cluster.peerList(testing.allocator);
    defer testing.allocator.free(list_text);
    const dt_list = core.compat.nowNs() - t_list0;
    try testing.expect(dt_list < 50_000_000);

    // Explicit stop must join the stalled worker cleanly without hanging.
    const t_stop0 = core.compat.nowNs();
    cluster.stop();
    const dt_stop = core.compat.nowNs() - t_stop0;
    try testing.expect(dt_stop < 1_000_000_000);
}

test "async peer worker: FIFO preserves VRABITQ_INSTALL before subsequent bq:* SET frames" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const testing = std.testing;

    const listen_addr = try core.compat.net.Address.parseIp("127.0.0.1", 0);
    var listener = try listen_addr.listen(.{ .reuse_address = true });
    defer listener.deinit();
    const port = listener.getPort();

    var store = try Store.init(testing.allocator, .{ .persistence = .none });
    defer store.deinit();
    var bus = EventBus.init(testing.allocator);
    defer bus.deinit();

    var cluster = Cluster.init(testing.allocator, &store, &bus, .{
        .peer_port = port,
        .config_dir = "/tmp/wormdb-test-nonexistent-fifo-peer",
    });
    defer cluster.deinit();

    const ReceiverCtx = struct {
        listener: *core.compat.net.ServerCompat,
        allocator: std.mem.Allocator,
        received_vrabitq_first: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        received_bq1_second: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        received_bq2_third: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(ctx: *@This()) void {
            defer ctx.done.store(true, .release);
            var conn = ctx.listener.accept() catch return;
            defer conn.stream.close();

            var magic: [2]u8 = undefined;
            readExactFromStream(&conn.stream, &magic) catch return;
            if (!std.mem.eql(u8, &magic, &wire.REPL_MAGIC)) return;

            // Accept and close the one-shot root-sync probe so anti-entropy
            // immediately falls back to (empty) full sync and drains the FIFO queue.
            if (ctx.listener.accept()) |probe| {
                var probe_stream = probe.stream;
                probe_stream.close();
            } else |_| {}

            // Read frames in order: expect vrabitq_install, then bq:vec:demo:1, then bq:vec:demo:2.
            var seen_vrabitq = false;
            var seen_bq1 = false;
            for (0..8) |_| {
                const cmd = wire.readFrameAlloc(&conn.stream, ctx.allocator) catch break;
                defer protocol.deinitCommand(ctx.allocator, cmd);
                switch (cmd) {
                    .vrabitq_install => |p| {
                        if (std.mem.eql(u8, p.namespace, "vec:demo:") and !seen_bq1) {
                            seen_vrabitq = true;
                            ctx.received_vrabitq_first.store(true, .release);
                        }
                    },
                    .set => |p| {
                        if (std.mem.eql(u8, p.key, "bq:vec:demo:1") and seen_vrabitq) {
                            seen_bq1 = true;
                            ctx.received_bq1_second.store(true, .release);
                        } else if (std.mem.eql(u8, p.key, "bq:vec:demo:2") and seen_bq1) {
                            ctx.received_bq2_third.store(true, .release);
                            return;
                        }
                    },
                    else => {},
                }
            }
        }
    };

    var rx = ReceiverCtx{ .listener = &listener, .allocator = testing.allocator };
    const rx_thread = try std.Thread.spawn(core.compat.thread_start, ReceiverCtx.run, .{&rx});
    defer rx_thread.join();

    const mesh_ip = [4]u8{ 10, 99, 0, 3 };
    var peer_ptr: *PeerConnection = undefined;
    {
        cluster.mutex.lock();
        defer cluster.mutex.unlock();
        peer_ptr = cluster.createPeerLocked(mesh_ip, .{ 127, 0, 0, 1 }) orelse return error.OutOfMemory;
        // Skip anti-entropy probe in this FIFO test (listener accepts one connection).
        peer_ptr.mutex.lock();
        peer_ptr.needs_sync = false;
        peer_ptr.mutex.unlock();
    }

    // Enqueue VRABITQ_INSTALL followed immediately by bq:* SET frames on the same peer queue.
    const dim: u32 = 4;
    const centroid_f32 = [_]f32{ 1.0, 2.0, 3.0, 4.0 };
    const rotation_f32 = [_]f32{
        1, 0, 0, 0,
        0, 1, 0, 0,
        0, 0, 1, 0,
        0, 0, 0, 1,
    };
    try cluster.replicateVrabitqInstall(.{
        .namespace = "vec:demo:",
        .dim = dim,
        .seed = 42,
        .centroid = std.mem.sliceAsBytes(&centroid_f32),
        .rotation = std.mem.sliceAsBytes(&rotation_f32),
    });
    try cluster.replicateWrite("bq:vec:demo:1", "code1", false);
    try cluster.replicateWrite("bq:vec:demo:2", "code2", false);

    // Wait up to 2s for receiver to observe all three frames in exact order.
    const deadline = core.compat.nowNs() + 2_000_000_000;
    while (!rx.done.load(.acquire) and core.compat.nowNs() < deadline) {
        core.compat.io().sleep(.fromMilliseconds(5), .awake) catch {};
    }

    cluster.stop();
    try testing.expect(rx.received_vrabitq_first.load(.acquire));
    try testing.expect(rx.received_bq1_second.load(.acquire));
    try testing.expect(rx.received_bq2_third.load(.acquire));
}

test "async peer worker: queue overflow drops entries, marks needs_sync, and never blocks" {
    const testing = std.testing;

    var store = try Store.init(testing.allocator, .{ .persistence = .none });
    defer store.deinit();
    var bus = EventBus.init(testing.allocator);
    defer bus.deinit();

    var cluster = Cluster.init(testing.allocator, &store, &bus, .{
        .peer_port = 1, // closed/unreachable port
        .config_dir = "/tmp/wormdb-test-nonexistent-overflow-peer",
    });
    defer cluster.deinit();

    // Prevent spawning a worker thread so we can inspect deterministic queue overflow state.
    cluster.shutting_down.store(true, .release);

    const mesh_ip = [4]u8{ 10, 99, 0, 4 };
    var peer_ptr: *PeerConnection = undefined;
    {
        cluster.mutex.lock();
        defer cluster.mutex.unlock();
        peer_ptr = cluster.createPeerLocked(mesh_ip, .{ 127, 0, 0, 1 }) orelse return error.OutOfMemory;
        peer_ptr.mutex.lock();
        peer_ptr.needs_sync = false;
        peer_ptr.max_queue_entries = 3;
        peer_ptr.max_queue_bytes = 256;
        peer_ptr.mutex.unlock();
    }

    // 3 small writes fit within bounds.
    try cluster.replicateWrite("k1", "v1", false);
    try cluster.replicateWrite("k2", "v2", false);
    try cluster.replicateWrite("k3", "v3", false);
    {
        peer_ptr.mutex.lock();
        defer peer_ptr.mutex.unlock();
        try testing.expectEqual(@as(usize, 3), peer_ptr.queue.len);
        try testing.expect(!peer_ptr.needs_sync);
    }

    // 4th write overflows entry count: queue is cleared and needs_sync becomes true.
    try cluster.replicateWrite("k4", "v4", false);
    {
        peer_ptr.mutex.lock();
        defer peer_ptr.mutex.unlock();
        try testing.expectEqual(@as(usize, 0), peer_ptr.queue.len);
        try testing.expectEqual(@as(usize, 0), peer_ptr.queue.bytes);
        try testing.expect(peer_ptr.needs_sync);
        peer_ptr.needs_sync = false;
    }

    // Oversized frame exceeding byte budget also triggers overflow without blocking.
    const big_val = try testing.allocator.alloc(u8, 512);
    defer testing.allocator.free(big_val);
    @memset(big_val, 'X');
    try cluster.replicateWrite("big", big_val, false);
    {
        peer_ptr.mutex.lock();
        defer peer_ptr.mutex.unlock();
        try testing.expectEqual(@as(usize, 0), peer_ptr.queue.len);
        try testing.expect(peer_ptr.needs_sync);
    }
}

test "async peer worker: full-sync fallback does not block concurrent Store.get or Store.set" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const testing = std.testing;

    const listen_addr = try core.compat.net.Address.parseIp("127.0.0.1", 0);
    var listener = try listen_addr.listen(.{ .reuse_address = true });
    defer listener.deinit();
    const port = listener.getPort();

    var store = try Store.init(testing.allocator, .{ .persistence = .none });
    defer store.deinit();
    var bus = EventBus.init(testing.allocator);
    defer bus.deinit();

    // Populate store across shards with large enough values so a stalled peer
    // socket blocks mid-full-sync on send().
    const val_buf = try testing.allocator.alloc(u8, 16 * 1024);
    defer testing.allocator.free(val_buf);
    @memset(val_buf, 'Z');
    for (0..256) |i| {
        var key_buf: [32]u8 = undefined;
        const key = try std.fmt.bufPrint(&key_buf, "sync:key:{d}", .{i});
        try store.set(key, val_buf, false);
    }

    var cluster = Cluster.init(testing.allocator, &store, &bus, .{
        .peer_port = port,
        .config_dir = "/tmp/wormdb-test-nonexistent-fullsync",
    });
    defer cluster.deinit();

    // Accept the replication connection (and any root-sync probe) and stall.
    const Staller = struct {
        listener: *core.compat.net.ServerCompat,
        stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        accepted_first: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This()) void {
            var conn1 = self.listener.accept() catch return;
            defer conn1.stream.close();
            self.accepted_first.store(true, .release);
            // If worker opens a root-sync probe, accept and close it immediately so
            // worker falls back to fullSyncToPeer on conn1 (which never reads!).
            var conn2 = self.listener.accept() catch {
                while (!self.stop.load(.acquire)) core.compat.io().sleep(.fromMilliseconds(5), .awake) catch {};
                return;
            };
            conn2.stream.close();
            while (!self.stop.load(.acquire)) {
                core.compat.io().sleep(.fromMilliseconds(5), .awake) catch {};
            }
        }
    };

    var staller = Staller{ .listener = &listener };
    const stall_thread = try std.Thread.spawn(core.compat.thread_start, Staller.run, .{&staller});
    defer {
        staller.stop.store(true, .release);
        // Unblock accept() if staller is still waiting for conn2.
        if (core.compat.net.tcpConnectToAddress(core.compat.net.Address.initIp4(.{ 127, 0, 0, 1 }, port))) |s| {
            var sm = s;
            sm.close();
        } else |_| {}
        stall_thread.join();
    }

    const mesh_ip = [4]u8{ 10, 99, 0, 5 };
    {
        cluster.mutex.lock();
        defer cluster.mutex.unlock();
        _ = cluster.createPeerLocked(mesh_ip, .{ 127, 0, 0, 1 }) orelse return error.OutOfMemory;
    }

    // Wait for worker to connect and start full-sync.
    const deadline = core.compat.nowNs() + 2_000_000_000;
    while (!staller.accepted_first.load(.acquire) and core.compat.nowNs() < deadline) {
        core.compat.io().sleep(.fromMilliseconds(2), .awake) catch {};
    }
    core.compat.io().sleep(.fromMilliseconds(20), .awake) catch {};

    // Concurrent Store.get and Store.set across shards must NOT stall while
    // fullSyncToPeer is blocked writing to the stalled peer socket.
    var max_op_ns: i128 = 0;
    for (0..64) |i| {
        var key_buf: [32]u8 = undefined;
        const key = try std.fmt.bufPrint(&key_buf, "sync:key:{d}", .{i});
        const t0 = core.compat.nowNs();
        try testing.expect(store.get(key) != null);
        try store.set(key, "updated", false);
        const dt = core.compat.nowNs() - t0;
        if (dt > max_op_ns) max_op_ns = dt;
    }
    try testing.expect(max_op_ns < 50_000_000);

    cluster.stop();
}

test "async peer worker: requestCheckpointWitnesses returns accurate counts" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const testing = std.testing;

    const listen_addr = try core.compat.net.Address.parseIp("127.0.0.1", 0);
    var listener = try listen_addr.listen(.{ .reuse_address = true });
    defer listener.deinit();
    const port = listener.getPort();

    var store = try Store.init(testing.allocator, .{ .persistence = .none });
    defer store.deinit();
    var bus = EventBus.init(testing.allocator);
    defer bus.deinit();

    var cluster = Cluster.init(testing.allocator, &store, &bus, .{
        .peer_port = port,
        .config_dir = "/tmp/wormdb-test-nonexistent-witness",
    });
    defer cluster.deinit();

    const WitnessRx = struct {
        listener: *core.compat.net.ServerCompat,
        allocator: std.mem.Allocator,
        received_witness_exec: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This()) void {
            defer self.done.store(true, .release);
            var conn = self.listener.accept() catch return;
            defer conn.stream.close();
            var magic: [2]u8 = undefined;
            readExactFromStream(&conn.stream, &magic) catch return;
            // Accept and close the one-shot root-sync probe so anti-entropy completes immediately.
            if (self.listener.accept()) |probe| {
                var probe_stream = probe.stream;
                probe_stream.close();
            } else |_| {}
            const cmd = wire.readFrameAlloc(&conn.stream, self.allocator) catch return;
            defer protocol.deinitCommand(self.allocator, cmd);
            switch (cmd) {
                .exec => |e| {
                    if (std.mem.eql(u8, e.procedure, "append_log_witness") and e.args.len == 2) {
                        self.received_witness_exec.store(true, .release);
                    }
                },
                else => {},
            }
        }
    };

    var rx = WitnessRx{ .listener = &listener, .allocator = testing.allocator };
    const rx_thread = try std.Thread.spawn(core.compat.thread_start, WitnessRx.run, .{&rx});
    defer rx_thread.join();

    // Add one live peer and one dead peer.
    var live_peer: *PeerConnection = undefined;
    {
        cluster.mutex.lock();
        defer cluster.mutex.unlock();
        live_peer = cluster.createPeerLocked(.{ 10, 99, 0, 10 }, .{ 127, 0, 0, 1 }) orelse return error.OutOfMemory;
        live_peer.mutex.lock();
        live_peer.needs_sync = false;
        live_peer.wakeLocked();
        live_peer.mutex.unlock();

        const dead_peer = cluster.createPeerLocked(.{ 10, 99, 0, 11 }, .{ 127, 0, 0, 1 }) orelse return error.OutOfMemory;
        dead_peer.mutex.lock();
        dead_peer.is_dead = true;
        dead_peer.mutex.unlock();
    }

    // Wait for live_peer to connect (trigger connect by enqueuing a no-op? Wait:
    // needs_sync was false, so set needs_sync or wait after waking; let's connect
    // cleanly by sending a dummy write or letting needs_sync be false after connect).
    // Trigger connect on live_peer by marking needs_sync=false only AFTER connect?
    // Even simpler: send a witness request once connected — let's nudge worker to connect
    // by calling replicateWrite after or just waiting: since needs_sync=false and queue=0,
    // worker waits until a frame is queued. Let's enqueue a ping or mark connected via connect.
    live_peer.mutex.lock();
    live_peer.needs_sync = true;
    live_peer.wakeLocked();
    live_peer.mutex.unlock();

    const deadline = core.compat.nowNs() + 2_000_000_000;
    while (core.compat.nowNs() < deadline) {
        live_peer.mutex.lock();
        const is_conn = live_peer.connected;
        live_peer.mutex.unlock();
        if (is_conn) break;
        core.compat.io().sleep(.fromMilliseconds(2), .awake) catch {};
    }

    const requested = try cluster.requestCheckpointWitnesses("audit", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    try testing.expectEqual(@as(usize, 1), requested);

    while (!rx.done.load(.acquire) and core.compat.nowNs() < deadline) {
        core.compat.io().sleep(.fromMilliseconds(5), .awake) catch {};
    }
    cluster.stop();
    try testing.expect(rx.received_witness_exec.load(.acquire));
}

