//! WebSocket Gateway — browser-direct access to WormDB
//!
//! Embeds a WebSocket server inside the WormDB process. Each binary
//! WebSocket message maps 1:1 to a WormWire frame.
//!
//! Architecture:
//!   Browser → WebSocket (binary) → WS frame unwrap → WormWire decode → Executor → Response → WS frame wrap → Browser
//!
//! The gateway reuses the existing executor pipeline, event bus, and store —
//! identical code path as TCP connections.

const std = @import("std");
const core = @import("../core/mod.zig");
const storage = @import("../storage/mod.zig");
const protocol = @import("../protocol/mod.zig");
const wire = protocol.wire;
const event_mod = @import("../event/mod.zig");
const cluster_mod = @import("../cluster/mod.zig");
const executor = @import("executor.zig");
const domain = @import("../procedures/domain.zig");

/// Domain HTTP routes, registered at startup by the composition root from the domain manifests
/// (each domain package contributes its routes). Read-only during serving; the gateway holds no
/// domain URLs of its own.
var domain_routes: []const domain.Route = &.{};

/// Register the composed domains' HTTP routes. Call once at startup, before serving.
pub fn registerRoutes(routes: []const domain.Route) void {
    domain_routes = routes;
}

/// Domain WebSocket JSON-RPC methods, registered at startup from the manifests. The gateway owns the
/// WS framing + the executor; the WS dialect (method names, param shapes, row JSON) lives in the
/// domains. Read-only during serving.
var domain_ws_methods: []const domain.WsMethod = &.{};

/// Register the composed domains' WS JSON-RPC methods. Call once at startup, before serving.
pub fn registerWsMethods(methods: []const domain.WsMethod) void {
    domain_ws_methods = methods;
}

const auth = @import("auth.zig");
const AuthMintConfig = @import("../procedures/context.zig").AuthMintConfig;

const Store = storage.Store;
const EventBus = event_mod.EventBus;
const Command = core.types.Command;
const Response = core.types.Response;
const Cluster = cluster_mod.Cluster;
const Sha1 = std.crypto.hash.Sha1;
const ServerMetrics = @import("metrics.zig").ServerMetrics;
const ConnectionLimit = @import("connection_limit.zig").ConnectionLimit;

/// Per-IP accounting lives with the other admission budgets; the gateway's
/// name is kept so existing embedders and tests keep compiling.
pub const IpLimiter = @import("connection_limit.zig").IpLimiter;
const CommandRateLimiter = @import("connection_limit.zig").CommandRateLimiter;

/// Largest WebSocket payload accepted from an authenticated (or auth-exempt) client.
const WS_MAX_PAYLOAD: usize = 16 * 1024 * 1024;
/// Largest payload accepted before AUTH succeeds on an enforcing listener: an SCT is
/// well under 1 KiB, so an anonymous peer never gets to reserve megabytes per connection.
const PRE_AUTH_MAX_PAYLOAD: usize = 16 * 1024;
/// Per-connection arena memory kept across commands; anything beyond is returned after a
/// large frame instead of staying mapped for the connection's lifetime.
const ARENA_RETAIN_LIMIT: usize = 256 * 1024;

/// WebSocket gateway server.
pub const Gateway = struct {
    allocator: std.mem.Allocator,
    store: *Store,
    event_bus: *EventBus,
    cluster: ?*Cluster,
    port: u16,
    running: std.atomic.Value(bool),
    /// Ed25519 public keys for SCT verification. Empty means AUTH cannot succeed; it does NOT
    /// disable auth — commands are still rejected when `auth_required` is true (fail closed).
    public_keys: []const auth.PublicKey,
    /// Maximum token lifetime in seconds (0 = no limit).
    max_token_age: u64,
    /// Whether this listener enforces auth (= `cfg.auth.require_auth && cfg.gateway.auth_enabled`).
    /// True ⇒ executor rejects unauthenticated protected commands; false ⇒ listener opted out.
    auth_required: bool,
    /// Optional server-side SCT minting config.
    auth_mint: ?AuthMintConfig,
    /// Optional shared liveness/concurrency counters surfaced by STATUS.
    metrics: ?*ServerMetrics,
    /// Max concurrent connections per peer IP. 0 = unlimited (the default — #89:
    /// a small cap breaks NAT'd multiplayer sites and localhost capacity benches).
    /// Set before start(), e.g. from `cfg.gateway.max_connections_per_ip`.
    max_connections_per_ip: u32,
    /// Skip the per-IP cap for loopback peers (127.0.0.0/8, ::1) so local benches
    /// can open many sockets from one address. Set before start().
    per_ip_exempt_loopback: bool,
    ip_limiter: IpLimiter,
    /// Global budget also covers loopback, unknown IPs and HTTP handshakes.
    max_connections: usize = 256,
    timeout_ms: usize = 30000,
    /// Per-connection command rate limit (data frames per second); 0 = unlimited.
    /// Set before start(), e.g. from `cfg.gateway.max_commands_per_sec`.
    max_commands_per_sec: u32 = 0,
    connection_limit: ConnectionLimit = .{},

    pub fn init(
        allocator: std.mem.Allocator,
        store: *Store,
        event_bus: *EventBus,
        cluster: ?*Cluster,
        port: u16,
    ) Gateway {
        return initWithMetrics(allocator, store, event_bus, cluster, port, null);
    }

    pub fn initWithMetrics(
        allocator: std.mem.Allocator,
        store: *Store,
        event_bus: *EventBus,
        cluster: ?*Cluster,
        port: u16,
        metrics: ?*ServerMetrics,
    ) Gateway {
        return .{
            .allocator = allocator,
            .store = store,
            .event_bus = event_bus,
            .cluster = cluster,
            .port = port,
            .running = std.atomic.Value(bool).init(false),
            .public_keys = &.{},
            .max_token_age = 0,
            .auth_required = false,
            .auth_mint = null,
            .metrics = metrics,
            .max_connections_per_ip = 0,
            .per_ip_exempt_loopback = true,
            .ip_limiter = IpLimiter.init(allocator),
        };
    }

    /// Release per-IP accounting memory. Call only after the accept loop has
    /// stopped and connection threads have drained (connection threads are
    /// detached, so in practice: at process exit).
    pub fn deinit(self: *Gateway) void {
        self.ip_limiter.deinit();
    }

    pub fn attachMetrics(self: *Gateway, metrics: *ServerMetrics) void {
        self.metrics = metrics;
    }

    /// Apply per-IP admission settings (typically from `cfg.gateway`). Call before start().
    pub fn setPerIpLimit(self: *Gateway, max_per_ip: u32, exempt_loopback: bool) void {
        self.max_connections_per_ip = max_per_ip;
        self.per_ip_exempt_loopback = exempt_loopback;
    }

    /// Run the gateway on a dedicated thread. Call from main after server start.
    pub fn start(self: *Gateway) !std.Thread {
        if (self.max_connections == 0 or self.timeout_ms == 0) return error.InvalidConnectionLimits;
        return try std.Thread.spawn(core.compat.thread_start, runLoop, .{self});
    }

    fn runLoop(self: *Gateway) void {
        self.running.store(true, .release);

        const addr = core.compat.net.Address.parseIp("0.0.0.0", self.port) catch |err| {
            std.log.err("Gateway: invalid bind address: {}", .{err});
            return;
        };
        // Large kernel backlog: multiplayer join storms open many WS sockets at once.
        var listener = addr.listen(.{ .reuse_address = true, .kernel_backlog = 1024 }) catch |err| {
            std.log.err("Gateway: listen failed on port {d}: {}", .{ self.port, err });
            return;
        };
        defer listener.deinit();

        std.log.info("Gateway listening on 0.0.0.0:{d} (WebSocket{s}, backlog=1024)", .{
            self.port,
            if (self.auth_required) @as([]const u8, ", auth required") else @as([]const u8, ""),
        });
        if (self.max_connections_per_ip > 0) {
            std.log.info("Gateway: per-IP connection cap: {d}{s}", .{
                self.max_connections_per_ip,
                if (self.per_ip_exempt_loopback) @as([]const u8, " (loopback exempt)") else @as([]const u8, ""),
            });
        }

        while (self.running.load(.acquire)) {
            var conn = listener.accept() catch |err| {
                std.log.debug("Gateway: accept error: {}", .{err});
                continue;
            };
            if (!self.connection_limit.acquire(self.max_connections)) {
                conn.stream.close();
                continue;
            }
            conn.stream.read_limit_ns = core.compat.nowNs() + @as(i128, self.timeout_ms) * 1_000_000;
            // Per-IP admission (#89): enforced only when a cap is configured AND the
            // peer address resolves. An unresolvable peer is admitted uncounted —
            // never rejected — because it cannot be attributed to an IP.
            var ip_key: ?IpLimiter.Key = null;
            if (self.max_connections_per_ip > 0) {
                if (core.compat.getPeerAddress(conn.stream.getHandle())) |peer| {
                    const key = IpLimiter.keyFromAddress(peer.inner);
                    if (!(self.per_ip_exempt_loopback and IpLimiter.isLoopback(key))) {
                        if (self.ip_limiter.acquire(key, self.max_connections_per_ip)) {
                            ip_key = key;
                        } else {
                            std.log.warn("Gateway: rejecting connection from {f}: per-IP cap reached ({d} active)", .{
                                peer.inner, self.max_connections_per_ip,
                            });
                            if (self.metrics) |metrics| metrics.recordGatewayPerIpRejection();
                            conn.stream.close();
                            self.connection_limit.release();
                            continue;
                        }
                    }
                }
            }
            // Spawn a thread per connection — simple and sufficient for browser clients.
            // Browser connections are long-lived and few in number compared to TCP backend traffic.
            const thread = std.Thread.spawn(core.compat.thread_start, handleConnection, .{ self, conn, ip_key }) catch |err| {
                std.log.warn("Gateway: spawn thread failed: {}", .{err});
                if (ip_key) |key| self.ip_limiter.release(key);
                conn.stream.close();
                self.connection_limit.release();
                continue;
            };
            thread.detach();
        }
    }

    fn handleConnection(self: *Gateway, conn: core.compat.net.ServerCompat.Connection, ip_key: ?IpLimiter.Key) void {
        defer self.connection_limit.release();
        defer if (ip_key) |key| self.ip_limiter.release(key);
        var stream = conn.stream;
        stream.beginRead(self.timeout_ms, false);
        if (self.metrics) |metrics| metrics.beginGatewayThread();
        defer if (self.metrics) |metrics| metrics.endGatewayThread();
        defer stream.close();

        // Disable Nagle for low-latency request/response
        core.compat.setNoDelay(stream.getHandle());
        // Bound sends so a slow WebSocket peer cannot pin a publisher thread (#84).
        core.compat.setSendTimeoutMs(stream.getHandle(), 2_000);
        stream.write_timeout_ms = 2_000;

        // Step 1: WebSocket handshake
        var request_buf: [4096]u8 = undefined;
        const request = readHttpRequest(&stream, &request_buf) orelse return;
        if (!self.auth_required) stream.read_limit_ns = null;

        const ws_key = extractWebSocketKey(request) orelse {
            // Not a WebSocket upgrade — serve the plain-HTTP domain routes (GET /api/...),
            // so HTTP clients consume the domain's REST contract with no app tier.
            self.serveHttp(&stream, &request_buf, request);
            return;
        };

        // Compute Sec-WebSocket-Accept
        const accept_value = computeAcceptKey(ws_key);
        var response_buf: [256]u8 = undefined;
        const response = std.fmt.bufPrint(
            &response_buf,
            "HTTP/1.1 101 Switching Protocols\r\n" ++
                "Upgrade: websocket\r\n" ++
                "Connection: Upgrade\r\n" ++
                "Sec-WebSocket-Accept: {s}\r\n" ++
                "\r\n",
            .{accept_value},
        ) catch return;
        stream.writeAll(response) catch return;
        if (self.metrics) |metrics| metrics.beginGatewayWebSocket();
        defer if (self.metrics) |metrics| metrics.endGatewayWebSocket();

        // Step 2: WebSocket session — command loop
        // Heap-allocate ConnContext so EventBus retain/release can outlive this
        // stack frame if publishers are mid-deliver during teardown (#91 UAF).
        const conn_ctx = self.allocator.create(ConnContext) catch return;
        conn_ctx.* = ConnContext.init(self.allocator, self.event_bus, &stream);
        conn_ctx.auth_required = self.auth_required;
        conn_ctx.rate_limiter = CommandRateLimiter.init(self.max_commands_per_sec, core.compat.nowNs());
        defer conn_ctx.connectionDone();

        var cmd_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer cmd_arena.deinit();

        while (self.running.load(.acquire)) {
            // Check if token expired mid-session
            self.expireAuthState(conn_ctx, &stream);

            // Read one WebSocket frame
            stream.beginRead(self.timeout_ms, !self.auth_required or conn_ctx.auth_state != null);
            // Until AUTH succeeds on an enforcing listener only small frames are read (B3).
            const max_payload: usize = if (self.auth_required and conn_ctx.auth_state == null) PRE_AUTH_MAX_PAYLOAD else WS_MAX_PAYLOAD;
            const ws_frame = readWsFrame(&stream, self.allocator, max_payload) orelse return;
            defer if (ws_frame.allocated) self.allocator.free(ws_frame.payload);
            // The token can expire while waiting for this frame.
            self.expireAuthState(conn_ctx, &stream);

            switch (ws_frame.opcode) {
                0x08 => {
                    // Close frame — send close reply and exit
                    conn_ctx.sendWsFrame(0x08, ws_frame.payload) catch {};
                    return;
                },
                0x09 => {
                    // Ping — respond with pong
                    conn_ctx.sendWsFrame(0x0A, ws_frame.payload) catch {};
                    continue;
                },
                0x0A => continue, // Pong — ignore
                0x02 => {}, // Binary — process below
                0x01 => {
                    // Text frame — the domain WebSocket dialect (JSON-RPC 2.0). Reuses the
                    // same store/segment; streams notifications back as text frames.
                    if (conn_ctx.rate_limiter) |*limiter| {
                        if (!limiter.allow(core.compat.nowNs())) {
                            conn_ctx.sendWsFrame(0x01, "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32000,\"message\":\"rate limited\"}}") catch return;
                            continue;
                        }
                    }
                    _ = cmd_arena.reset(.{ .retain_with_limit = ARENA_RETAIN_LIMIT });
                    self.handleJsonRpc(conn_ctx, cmd_arena.allocator(), ws_frame.payload);
                    continue;
                },
                else => {
                    // Other opcodes — reject
                    conn_ctx.sendWsCloseWithCode(1003) catch {};
                    return;
                },
            }

            // Per-connection command budget (C3): over the limit, the frame is
            // answered with an error and not executed.
            if (conn_ctx.rate_limiter) |*limiter| {
                if (!limiter.allow(core.compat.nowNs())) {
                    conn_ctx.sendWireResponse(.{ .err = "rate limited" }) catch return;
                    continue;
                }
            }

            // Step 3: Parse WormWire command from WebSocket binary payload
            _ = cmd_arena.reset(.{ .retain_with_limit = ARENA_RETAIN_LIMIT });
            const arena_alloc = cmd_arena.allocator();

            const payload = ws_frame.payload;
            if (payload.len < 5) {
                const err_resp = wireEncodeError("frame too short");
                conn_ctx.sendWsFrame(0x02, err_resp) catch return;
                continue;
            }

            const cmd_id_raw = payload[0];
            const cmd_id = core.compat.intToEnum(core.types.CommandId, cmd_id_raw) catch {
                const err_resp = wireEncodeError("unknown command");
                conn_ctx.sendWsFrame(0x02, err_resp) catch return;
                continue;
            };
            const payload_len = std.mem.readInt(u32, payload[1..5], .big);
            if (5 + payload_len > payload.len) {
                const err_resp = wireEncodeError("incomplete frame");
                conn_ctx.sendWsFrame(0x02, err_resp) catch return;
                continue;
            }

            const cmd_payload = payload[5 .. 5 + payload_len];
            const cmd = wire.parseCommandPayloadZeroCopy(cmd_id, cmd_payload, arena_alloc) catch {
                const err_resp = wireEncodeError("malformed command");
                conn_ctx.sendWsFrame(0x02, err_resp) catch return;
                continue;
            };
            if (self.metrics) |metrics| metrics.beginGatewayCommand();
            defer if (self.metrics) |metrics| metrics.endGatewayCommand();

            // Step 4: Handle AUTH command at connection level
            const resp = switch (cmd) {
                .auth => |token| blk: {
                    if (self.public_keys.len == 0) {
                        break :blk Response{ .err = "auth not configured" };
                    }
                    const state = auth.verifyAndParse(
                        token,
                        self.public_keys,
                        self.allocator,
                        self.max_token_age,
                    ) catch |err| {
                        const msg: []const u8 = switch (err) {
                            error.InvalidSignature => "invalid signature",
                            error.TokenExpired => "token expired",
                            error.TokenNotYetValid => "token not yet valid",
                            error.TokenTooLongLived => "token lifetime exceeds max",
                            error.TokenTooShort, error.MalformedToken => "malformed token",
                            else => "auth failed",
                        };
                        break :blk Response{ .err = msg };
                    };
                    conn_ctx.replaceAuthState(state);
                    stream.read_limit_ns = if (self.auth_required) state.readDeadlineNs() else null;
                    break :blk Response.ok;
                },
                .subscribe => |params| blk: {
                    // Check capability for subscribe
                    if (self.auth_required) {
                        if (conn_ctx.auth_state) |*state| {
                            if (!state.permits(.subscribe, params.channel)) {
                                break :blk Response{ .err = "permission denied" };
                            }
                        } else {
                            break :blk Response{ .err = "auth required" };
                        }
                    }
                    conn_ctx.subscribe(params.channel, params.filter) catch |err| {
                        break :blk Response{ .err = switch (err) {
                            error.InvalidPredicate => "invalid filter",
                            else => "subscription failed",
                        } };
                    };
                    break :blk Response.ok;
                },
                .unsubscribe => |channel| blk: {
                    conn_ctx.unsubscribe(channel);
                    break :blk Response.ok;
                },
                else => blk: {
                    // Authorization is enforced once, in executor.execute (the unified
                    // chokepoint). When auth is required, pass `.enforce`; when auth is
                    // not required but signing keys are configured, pass `.optional` so
                    // connections that send `AUTH` expose `ctx.identity()` to domain procs.
                    break :blk executor.execute(.{
                        .allocator = arena_alloc,
                        .store = self.store,
                        .event_bus = self.event_bus,
                        .cluster = self.cluster,
                        .auth = if (self.auth_required)
                            .{ .enforce = if (conn_ctx.auth_state) |*s| s else null }
                        else if (self.public_keys.len > 0)
                            .{ .optional = if (conn_ctx.auth_state) |*s| s else null }
                        else
                            .disabled,
                        .auth_mint = self.auth_mint,
                        .metrics = self.metrics,
                    }, cmd) catch |err| {
                        const err_msg: []const u8 = switch (err) {
                            error.WormViolation => "WORM violation",
                            error.OutOfMemory => "out of memory",
                            error.IoError => "I/O error",
                            error.KeyNotFound => "key not found",
                            error.Corruption => "data corruption",
                        };
                        break :blk Response{ .err = err_msg };
                    };
                },
            };

            // Step 6: Encode WormWire response and send as WebSocket binary frame
            // (serialized with event fanout via ConnContext.write_mutex — #84)
            conn_ctx.sendWireResponse(resp) catch return;
            if (self.metrics) |metrics| metrics.completeGatewayCommand(responseSucceeded(resp));
        }
    }

    fn expireAuthState(self: *Gateway, conn: *ConnContext, stream: *core.compat.net.Stream) void {
        if (conn.auth_state) |*current| {
            if (current.isExpired()) {
                conn.replaceAuthState(null);
                stream.read_limit_ns = core.compat.nowNs() + @as(i128, self.timeout_ms) * 1_000_000;
            }
        }
    }

    // --- Plain HTTP (domain routes) ---
    //
    // Answers `GET /api/...` directly over HTTP/1.1 by routing to an EXEC procedure and returning its
    // JSON value — the SAME executor pipeline as WormWire/WS clients, no application tier. Keep-alive
    // loop so HTTP clients (and reverse proxies) get connection reuse. The DB *is* the API server.

    fn serveHttp(self: *Gateway, stream: *core.compat.net.Stream, request_buf: *[4096]u8, first: []const u8) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var current = first;
        while (self.running.load(.acquire)) {
            _ = arena.reset(.retain_capacity);
            if (!self.handleHttpRequest(stream, arena.allocator(), current)) return;
            stream.beginRead(self.timeout_ms, false);
            current = readHttpRequest(stream, request_buf) orelse return;
        }
    }

    /// Largest plain-HTTP POST body accepted on domain routes (64 KiB — keeps HTTP DoS-safe).
    const HTTP_MAX_BODY: usize = 64 * 1024;

    /// Handle one HTTP request. Returns true to keep the connection alive.
    fn handleHttpRequest(self: *Gateway, stream: *core.compat.net.Stream, alloc: std.mem.Allocator, request: []const u8) bool {
        const line_end = std.mem.indexOf(u8, request, "\r\n") orelse return false;
        const line = request[0..line_end];
        if (self.metrics) |metrics| metrics.beginGatewayCommand();
        defer if (self.metrics) |metrics| metrics.endGatewayCommand();

        const sp1 = std.mem.indexOfScalar(u8, line, ' ') orelse return false;
        const method = line[0..sp1];
        const is_get = std.mem.eql(u8, method, "GET");
        const is_post = std.mem.eql(u8, method, "POST");
        const is_head = std.mem.eql(u8, method, "HEAD");
        if (!is_get and !is_post and !is_head) {
            const written = writeHttp(stream, 405, "text/plain", "", "method not allowed", false);
            if (written) {
                if (self.metrics) |metrics| metrics.completeGatewayCommand(false);
            }
            return written;
        }
        const after = line[sp1 + 1 ..];
        const sp2 = std.mem.indexOfScalar(u8, after, ' ') orelse return false;
        var path = after[0..sp2];
        var query: []const u8 = "";
        if (std.mem.indexOfScalar(u8, path, '?')) |q| {
            query = path[q + 1 ..]; // domain endpoints take filter/sort/page params here
            path = path[0..q];
        }

        const hdr_end = std.mem.indexOf(u8, request, "\r\n\r\n") orelse return false;
        const headers = if (hdr_end > line_end + 2) request[line_end + 2 .. hdr_end] else "";
        const already_read = request[hdr_end + 4 ..];

        var body: []const u8 = "";
        if (is_post) {
            const cl_raw = extractHeaderValue(headers, "Content-Length");
            const content_len: usize = if (cl_raw) |s|
                std.fmt.parseInt(usize, s, 10) catch {
                    _ = writeHttp(stream, 400, "text/plain", "", "bad content-length", false);
                    return false;
                }
            else
                0;
            if (content_len > HTTP_MAX_BODY) {
                _ = writeHttp(stream, 413, "text/plain", "", "payload too large", false);
                return false;
            }
            if (content_len > 0) {
                if (already_read.len >= content_len) {
                    body = already_read[0..content_len];
                } else {
                    const buf = alloc.alloc(u8, content_len) catch return false;
                    @memcpy(buf[0..already_read.len], already_read);
                    if (readExact(stream, buf[already_read.len..]) == null) return false;
                    body = buf;
                }
            }
        }

        if (self.route(alloc, method, path, query, headers, body)) |r| {
            const written = writeHttp(stream, r.status, r.content_type, r.extra_headers, r.body, is_head);
            if (written) {
                if (self.metrics) |metrics| metrics.completeGatewayCommand(r.status < 400);
            }
            return written;
        }
        const written = writeHttp(stream, 404, "text/plain", "", "not found", is_head);
        if (written) {
            if (self.metrics) |metrics| metrics.completeGatewayCommand(false);
        }
        return written;
    }

    fn extractHeaderValue(headers: []const u8, name: []const u8) ?[]const u8 {
        var it = std.mem.splitSequence(u8, headers, "\r\n");
        while (it.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (asciiEqlIgnoreCase(line[0..colon], name)) {
                return std.mem.trim(u8, line[colon + 1 ..], " \t");
            }
        }
        return null;
    }

    const RouteResult = struct {
        body: []const u8,
        content_type: []const u8,
        extra_headers: []const u8 = "",
        status: u16 = 200,
    };

    /// Match the request path against the registered domain routes (manifest-contributed). The first
    /// route whose `prefix` segments match wins; its builder maps the remaining path segments + query
    /// to an EXEC call. No domain URLs are hard-coded here — they live in each domain package's manifest.
    fn route(
        self: *Gateway,
        alloc: std.mem.Allocator,
        method: []const u8,
        path: []const u8,
        query: []const u8,
        headers: []const u8,
        req_body: []const u8,
    ) ?RouteResult {
        var segbuf: [16][]const u8 = undefined;
        var n: usize = 0;
        var it = std.mem.tokenizeScalar(u8, path, '/');
        while (it.next()) |s| {
            if (n >= segbuf.len) return null;
            segbuf[n] = s;
            n += 1;
        }
        const segs = segbuf[0..n];

        for (domain_routes) |r| {
            if (r.prefix.len > segs.len) continue;
            if (!segPrefixEql(r.prefix, segs[0..r.prefix.len])) continue;
            const caps = domain.Captures{
                .segs = segs[r.prefix.len..],
                .query = query,
                .method = method,
                .headers = headers,
                .body = req_body,
            };
            const call = r.build(alloc, &caps) orelse return null;
            const body = self.execProc(alloc, call.proc, call.args) orelse return null;
            if (call.response_adapter) |adapter| {
                const shaped = adapter(alloc, body);
                return .{
                    .body = shaped.body,
                    .content_type = shaped.content_type,
                    .extra_headers = shaped.extra_headers,
                    .status = shaped.status,
                };
            }
            const status = if (call.status_from_body) |f| f(body) else call.status;
            return .{
                .body = body,
                .content_type = call.content_type orelse "application/json",
                .extra_headers = call.extra_headers,
                .status = status,
            };
        }
        return null;
    }

    fn segPrefixEql(prefix: []const []const u8, segs: []const []const u8) bool {
        for (prefix, segs) |pseg, s| {
            if (!std.mem.eql(u8, pseg, s)) return false;
        }
        return true;
    }

    /// Run a procedure through the shared executor; return its `value` payload (or null on error).
    /// HTTP-GET/POST and JSON-RPC EXEC reach here with no per-connection token (Phase 1), so when
    /// this listener enforces auth the call passes `.enforce(null)` and the executor rejects it
    /// (fail-closed). Disable auth (or use mixed-mode optional auth) to expose public HTTP routes.
    fn execProc(self: *Gateway, alloc: std.mem.Allocator, proc: []const u8, args: []const []const u8) ?[]const u8 {
        const resp = executor.execute(.{
            .allocator = alloc,
            .store = self.store,
            .event_bus = self.event_bus,
            .cluster = self.cluster,
            .auth = if (self.auth_required)
                .{ .enforce = null }
            else if (self.public_keys.len > 0)
                .{ .optional = null }
            else
                .disabled,
            .auth_mint = self.auth_mint,
            .metrics = self.metrics,
        }, .{ .exec = .{ .procedure = proc, .args = args } }) catch return null;
        return switch (resp) {
            .value => |v| v orelse "null",
            else => null,
        };
    }

    fn writeHttp(
        stream: *core.compat.net.Stream,
        status: u16,
        content_type: []const u8,
        extra_headers: []const u8,
        body: []const u8,
        head_only: bool,
    ) bool {
        const reason: []const u8 = switch (status) {
            200 => "OK",
            201 => "Created",
            204 => "No Content",
            302 => "Found",
            303 => "See Other",
            400 => "Bad Request",
            401 => "Unauthorized",
            403 => "Forbidden",
            404 => "Not Found",
            405 => "Method Not Allowed",
            409 => "Conflict",
            413 => "Payload Too Large",
            429 => "Too Many Requests",
            500 => "Internal Server Error",
            503 => "Service Unavailable",
            else => "OK",
        };
        var hdr: [512]u8 = undefined;
        const h = std.fmt.bufPrint(
            &hdr,
            "HTTP/1.1 {d} {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: keep-alive\r\n",
            .{ status, reason, content_type, body.len },
        ) catch return false;
        stream.writeAll(h) catch return false;
        if (extra_headers.len > 0) {
            stream.writeAll(extra_headers) catch return false;
        }
        stream.writeAll("\r\n") catch return false;
        if (!head_only and body.len > 0) {
            stream.writeAll(body) catch return false;
        }
        return true;
    }

    // --- WebSocket JSON-RPC API (jsonrpc2-ws dialect) ---
    //
    // A text WS frame carries a JSON-RPC 2.0 request {method, params:{reqid, …}}. We stream results
    // back as `reqdata` notifications — one per row `{method, reqid, data}` — terminated by
    // `{method, reqid, end:true, status:200, error:null}`. The method set comes from the domains.

    // Per-WS-request state the trampolines below dereference — the gateway side of the WsCtx vtable.
    const WsImpl = struct {
        gw: *Gateway,
        conn: *ConnContext,
        a: std.mem.Allocator,
        method: []const u8,
        reqid: []const u8,
        completed: bool = false,
        failed: bool = false,
    };
    fn wsEmitTramp(impl: *anyopaque, data_json: []const u8) void {
        const w: *WsImpl = @ptrCast(@alignCast(impl));
        if (w.gw.wsData(w.conn, w.a, w.method, w.reqid, data_json)) {
            w.completed = true;
        } else {
            w.failed = true;
        }
    }
    fn wsEndTramp(impl: *anyopaque) void {
        const w: *WsImpl = @ptrCast(@alignCast(impl));
        if (w.gw.wsEnd(w.conn, w.a, w.method, w.reqid)) {
            w.completed = true;
        } else {
            w.failed = true;
        }
    }
    fn wsErrTramp(impl: *anyopaque, msg: []const u8) void {
        const w: *WsImpl = @ptrCast(@alignCast(impl));
        if (w.gw.wsErr(w.conn, w.a, w.method, w.reqid, msg)) {
            w.completed = true;
        }
        w.failed = true;
    }
    fn wsExecTramp(impl: *anyopaque, proc: []const u8, args: []const []const u8) ?[]const u8 {
        const w: *WsImpl = @ptrCast(@alignCast(impl));
        return w.gw.execProc(w.a, proc, args);
    }

    fn handleJsonRpc(self: *Gateway, conn: *ConnContext, a: std.mem.Allocator, text: []const u8) void {
        if (self.metrics) |metrics| metrics.beginGatewayCommand();
        defer if (self.metrics) |metrics| metrics.endGatewayCommand();

        const parsed = std.json.parseFromSlice(std.json.Value, a, text, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const root = parsed.value.object;
        const method = root.get("method") orelse return;
        if (method != .string) return;
        const m = method.string;
        const params: ?std.json.ObjectMap = if (root.get("params")) |p| (if (p == .object) p.object else null) else null;

        var reqid_buf: [80]u8 = undefined;
        const reqid = reqidStr(params, &reqid_buf);

        // Dispatch to the registered domain WS method; the handler streams via the WsCtx vtable.
        for (domain_ws_methods) |wm| {
            if (std.mem.eql(u8, wm.name, m)) {
                var impl = WsImpl{ .gw = self, .conn = conn, .a = a, .method = m, .reqid = reqid };
                const ctx = domain.WsCtx{
                    .impl = &impl,
                    .allocator = a,
                    .params = params,
                    .emitFn = wsEmitTramp,
                    .endFn = wsEndTramp,
                    .errFn = wsErrTramp,
                    .execFn = wsExecTramp,
                };
                wm.handler(&ctx);
                if (impl.completed) {
                    if (self.metrics) |metrics| metrics.completeGatewayCommand(!impl.failed);
                }
                return;
            }
        }
        if (self.wsErr(conn, a, m, reqid, "unknown method")) {
            if (self.metrics) |metrics| metrics.completeGatewayCommand(false);
        }
    }

    /// reqid re-emitted verbatim (number or JSON string); defaults to null.
    fn reqidStr(params: ?std.json.ObjectMap, buf: []u8) []const u8 {
        const p = params orelse return "null";
        const v = p.get("reqid") orelse return "null";
        return switch (v) {
            .integer => |i| std.fmt.bufPrint(buf, "{d}", .{i}) catch "null",
            .string => |s| std.fmt.bufPrint(buf, "\"{s}\"", .{s}) catch "null",
            else => "null",
        };
    }

    fn wsData(_: *Gateway, conn: *ConnContext, a: std.mem.Allocator, method: []const u8, reqid: []const u8, data_json: []const u8) bool {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(a);
        buf.appendSlice(a, "{\"jsonrpc\":\"2.0\",\"method\":\"reqdata\",\"params\":{\"method\":\"") catch return false;
        buf.appendSlice(a, method) catch return false;
        buf.appendSlice(a, "\",\"reqid\":") catch return false;
        buf.appendSlice(a, reqid) catch return false;
        buf.appendSlice(a, ",\"data\":") catch return false;
        buf.appendSlice(a, data_json) catch return false;
        buf.appendSlice(a, "}}") catch return false;
        conn.sendWsFrame(0x01, buf.items) catch return false;
        return true;
    }

    fn wsEnd(_: *Gateway, conn: *ConnContext, a: std.mem.Allocator, method: []const u8, reqid: []const u8) bool {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(a);
        buf.appendSlice(a, "{\"jsonrpc\":\"2.0\",\"method\":\"reqdata\",\"params\":{\"method\":\"") catch return false;
        buf.appendSlice(a, method) catch return false;
        buf.appendSlice(a, "\",\"reqid\":") catch return false;
        buf.appendSlice(a, reqid) catch return false;
        buf.appendSlice(a, ",\"end\":true,\"status\":200,\"error\":null}}") catch return false;
        conn.sendWsFrame(0x01, buf.items) catch return false;
        return true;
    }

    fn wsErr(_: *Gateway, conn: *ConnContext, a: std.mem.Allocator, method: []const u8, reqid: []const u8, msg: []const u8) bool {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(a);
        buf.appendSlice(a, "{\"jsonrpc\":\"2.0\",\"method\":\"reqdata\",\"params\":{\"method\":\"") catch return false;
        buf.appendSlice(a, method) catch return false;
        buf.appendSlice(a, "\",\"reqid\":") catch return false;
        buf.appendSlice(a, reqid) catch return false;
        buf.appendSlice(a, ",\"end\":true,\"status\":500,\"error\":\"") catch return false;
        buf.appendSlice(a, msg) catch return false;
        buf.appendSlice(a, "\"}}") catch return false;
        conn.sendWsFrame(0x01, buf.items) catch return false;
        return true;
    }

    // --- WebSocket Protocol Implementation ---

    const WsFrame = struct {
        opcode: u4,
        payload: []const u8,
        allocated: bool, // true if payload was heap-allocated (needs free)
    };

    fn readWsFrame(stream: *core.compat.net.Stream, allocator: std.mem.Allocator, max_payload: usize) ?WsFrame {
        // Read 2 byte header
        var header: [2]u8 = undefined;
        readExact(stream, &header) orelse return null;

        const opcode: u4 = @truncate(header[0] & 0x0F);
        const masked = (header[1] & 0x80) != 0;
        var payload_len: u64 = header[1] & 0x7F;

        if (payload_len == 126) {
            var ext: [2]u8 = undefined;
            readExact(stream, &ext) orelse return null;
            payload_len = std.mem.readInt(u16, &ext, .big);
        } else if (payload_len == 127) {
            var ext: [8]u8 = undefined;
            readExact(stream, &ext) orelse return null;
            payload_len = std.mem.readInt(u64, &ext, .big);
        }

        // Reject frames over the caller's cap (16 MiB once authenticated, a few KiB before).
        if (payload_len > max_payload) return null;

        var mask_key: [4]u8 = undefined;
        if (masked) {
            readExact(stream, &mask_key) orelse return null;
        }

        const len: usize = @intCast(payload_len);
        const buf = allocator.alloc(u8, len) catch return null;

        var read_total: usize = 0;
        while (read_total < len) {
            const n = stream.read(buf[read_total..]) catch {
                allocator.free(buf);
                return null;
            };
            if (n == 0) {
                allocator.free(buf);
                return null;
            }
            read_total += n;
        }

        // Unmask if needed (browser clients always mask)
        if (masked) {
            const mask_u32: u32 = @bitCast(mask_key);
            const mask_vec: @Vector(16, u8) = @bitCast(@as(@Vector(4, u32), @splat(mask_u32)));
            var j: usize = 0;
            while (j + 16 <= buf.len) : (j += 16) {
                const chunk: @Vector(16, u8) = buf[j..][0..16].*;
                buf[j..][0..16].* = chunk ^ mask_vec;
            }
            while (j < buf.len) : (j += 1) {
                buf[j] ^= mask_key[j % 4];
            }
        }

        return .{ .opcode = opcode, .payload = buf, .allocated = true };
    }

    fn sendWsFrame(stream: *core.compat.net.Stream, opcode: u8, payload: []const u8) !void {
        // Server-to-client frames are NOT masked (RFC 6455 §5.1)
        var header_buf: [10]u8 = undefined;
        var header_len: usize = 2;
        header_buf[0] = 0x80 | opcode; // FIN + opcode

        if (payload.len < 126) {
            header_buf[1] = @intCast(payload.len);
        } else if (payload.len <= 65535) {
            header_buf[1] = 126;
            std.mem.writeInt(u16, header_buf[2..4], @intCast(payload.len), .big);
            header_len = 4;
        } else {
            header_buf[1] = 127;
            std.mem.writeInt(u64, header_buf[2..10], @intCast(payload.len), .big);
            header_len = 10;
        }

        try stream.writeAll(header_buf[0..header_len]);
        if (payload.len > 0) {
            try stream.writeAll(payload);
        }
    }

    const WireListWriter = struct {
        list: *std.ArrayListUnmanaged(u8),
        allocator: std.mem.Allocator,

        pub fn writeAll(self: *WireListWriter, data: []const u8) !void {
            try self.list.appendSlice(self.allocator, data);
        }
    };

    fn encodeWireResponseAlloc(allocator: std.mem.Allocator, response: Response) ![]u8 {
        var encoded: std.ArrayListUnmanaged(u8) = .empty;
        errdefer encoded.deinit(allocator);

        var writer = WireListWriter{ .list = &encoded, .allocator = allocator };
        try wire.writeResponse(&writer, response);
        return try encoded.toOwnedSlice(allocator);
    }

    fn sendWireResponseFrame(stream: *core.compat.net.Stream, allocator: std.mem.Allocator, response: Response) !void {
        // Reserve 10 bytes at the front for the WebSocket frame header so we can
        // emit the WS header + WormWire response in a single writeAll syscall.
        var frame_buf: [10 + 65536]u8 = undefined;
        var fbw = wire.FixedBufWriter.init(frame_buf[10..]);
        wire.writeResponse(&fbw, response) catch |err| {
            if (err != error.NoSpaceLeft) return err;
            const encoded = try encodeWireResponseAlloc(allocator, response);
            defer allocator.free(encoded);
            try sendWsFrame(stream, 0x02, encoded);
            return;
        };
        const payload = fbw.getWritten();
        if (payload.len < 126) {
            frame_buf[8] = 0x82; // FIN + binary opcode (0x02)
            frame_buf[9] = @intCast(payload.len);
            try stream.writeAll(frame_buf[8 .. 10 + payload.len]);
        } else if (payload.len <= 65535) {
            frame_buf[6] = 0x82;
            frame_buf[7] = 126;
            std.mem.writeInt(u16, frame_buf[8..10], @intCast(payload.len), .big);
            try stream.writeAll(frame_buf[6 .. 10 + payload.len]);
        } else {
            frame_buf[0] = 0x82;
            frame_buf[1] = 127;
            std.mem.writeInt(u64, frame_buf[2..10], @intCast(payload.len), .big);
            try stream.writeAll(frame_buf[0 .. 10 + payload.len]);
        }
    }

    fn sendWsCloseWithCode(stream: *core.compat.net.Stream, code: u16) !void {
        var buf: [2]u8 = undefined;
        std.mem.writeInt(u16, &buf, code, .big);
        try sendWsFrame(stream, 0x08, &buf);
    }

    fn readExact(stream: *core.compat.net.Stream, dest: []u8) ?void {
        var offset: usize = 0;
        while (offset < dest.len) {
            const n = stream.read(dest[offset..]) catch return null;
            if (n == 0) return null;
            offset += n;
        }
    }

    // --- HTTP/WebSocket Handshake ---

    fn readHttpRequest(stream: *core.compat.net.Stream, buf: *[4096]u8) ?[]const u8 {
        var total: usize = 0;
        while (total < buf.len) {
            const n = stream.read(buf[total..]) catch return null;
            if (n == 0) return null;
            total += n;
            // Check for end of HTTP headers
            if (std.mem.indexOf(u8, buf[0..total], "\r\n\r\n") != null) {
                return buf[0..total];
            }
        }
        return null; // Headers too large
    }

    fn extractWebSocketKey(request: []const u8) ?[]const u8 {
        // Find "Sec-WebSocket-Key: " header (case-insensitive search on header name)
        var it = std.mem.splitSequence(u8, request, "\r\n");
        while (it.next()) |line| {
            if (line.len > 19) {
                // Check for "Sec-WebSocket-Key: " prefix (case-insensitive)
                if (asciiEqlIgnoreCase(line[0..19], "Sec-WebSocket-Key: ")) {
                    return std.mem.trim(u8, line[19..], " \t");
                }
            }
        }
        return null;
    }

    fn asciiEqlIgnoreCase(a: []const u8, b: []const u8) bool {
        if (a.len != b.len) return false;
        for (a, b) |ca, cb| {
            const la = if (ca >= 'A' and ca <= 'Z') ca + 32 else ca;
            const lb = if (cb >= 'A' and cb <= 'Z') cb + 32 else cb;
            if (la != lb) return false;
        }
        return true;
    }

    const WS_MAGIC_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

    fn computeAcceptKey(ws_key: []const u8) [28]u8 {
        var hasher = Sha1.init(.{});
        hasher.update(ws_key);
        hasher.update(WS_MAGIC_GUID);
        const hash = hasher.finalResult();

        var result: [28]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&result, &hash);
        return result;
    }

    // --- Helpers ---

    fn wireEncodeError(msg: []const u8) []const u8 {
        // Format: [0x03 (err code)][4B len][msg]
        // For common short messages we use comptime-known slices; for dynamic
        // messages the caller must use an arena-allocated buffer.
        _ = msg;
        // TODO: encode the actual message. For now, return a generic error.
        return &[_]u8{ 0x03, 0x00, 0x00, 0x00, 0x05 } ++ "error";
    }

    // --- Connection Context (manages subscriptions per WebSocket client) ---

    /// Send deadline for ONE event frame on the publish path; mirrors tcp.zig's
    /// EVENT_SEND_TIMEOUT_MS. A WebSocket subscriber that cannot take a frame in
    /// this window is evicted (`ConnContext.evictStalled`).
    const EVENT_SEND_TIMEOUT_MS: usize = 500;

    const ConnContext = struct {
        allocator: std.mem.Allocator,
        event_bus: *EventBus,
        stream: *core.compat.net.Stream,
        subscriptions: std.StringHashMap(u64),
        write_mutex: core.compat.Mutex,
        /// Only the connection thread mutates tokens. Event callbacks read them
        /// under write_mutex, which also guards replacement/free.
        auth_state: ?auth.TokenState = null,
        auth_required: bool = false,
        /// Set before unsub/teardown; event writers check this under write_mutex.
        closed: std.atomic.Value(bool) = .init(false),
        /// Per-connection command budget; null = unlimited. Connection thread only.
        rate_limiter: ?CommandRateLimiter = null,
        /// Ownership refs: 1 for the connection thread + 1 per EventBus retain.
        /// Freed only when the last ref drops (safe mid-deliver teardown — #91).
        refs: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),

        fn init(allocator: std.mem.Allocator, event_bus: *EventBus, stream: *core.compat.net.Stream) ConnContext {
            return .{
                .allocator = allocator,
                .event_bus = event_bus,
                .stream = stream,
                .subscriptions = std.StringHashMap(u64).init(allocator),
                .write_mutex = .{},
            };
        }

        /// Connection thread teardown: close for writes, drop subscriptions, drop
        /// the connection's ownership ref. Heap free happens in `release` when
        /// in-flight EventBus delivers finish (no UAF if publishers still hold us).
        fn connectionDone(self: *ConnContext) void {
            self.closed.store(true, .release);
            self.replaceAuthState(null);
            var iter = self.subscriptions.iterator();
            while (iter.next()) |entry| {
                self.event_bus.unsubscribe(entry.key_ptr.*, entry.value_ptr.*);
                self.allocator.free(entry.key_ptr.*);
            }
            self.subscriptions.deinit();
            // Drop connection ownership ref; heap free runs in releaseRef when
            // EventBus delivers finish (replaces bounded in_flight spin from
            // main's 3eea05e — that path could UAF if it timed out mid-deliver).
            self.releaseRef();
        }

        fn replaceAuthState(self: *ConnContext, next: ?auth.TokenState) void {
            self.write_mutex.lock();
            defer self.write_mutex.unlock();
            if (self.auth_state) |*state| auth.freeTokenState(self.allocator, state);
            self.auth_state = next;
        }

        fn retain(ctx: *anyopaque) void {
            const self: *ConnContext = @ptrCast(@alignCast(ctx));
            // Monotonic is enough for refcount increment (Copilot #92).
            _ = self.refs.fetchAdd(1, .monotonic);
        }

        fn release(ctx: *anyopaque) void {
            const self: *ConnContext = @ptrCast(@alignCast(ctx));
            self.releaseRef();
        }

        fn releaseRef(self: *ConnContext) void {
            // acq_rel on the last drop: free must not race prior writers that
            // only synchronized with .release on their fetchSub.
            if (self.refs.fetchSub(1, .acq_rel) == 1) {
                const a = self.allocator;
                a.destroy(self);
            }
        }

        fn subscribe(self: *ConnContext, channel: []const u8, filter: ?[]const u8) !void {
            if (self.subscriptions.contains(channel)) return;

            const channel_copy = try self.allocator.dupe(u8, channel);
            errdefer self.allocator.free(channel_copy);

            const sub_id = try self.event_bus.subscribeFilteredHooks(
                channel_copy,
                filter,
                null,
                @ptrCast(self),
                .{
                    .retain_fn = ConnContext.retain,
                    .release_fn = ConnContext.release,
                    .event_fn = ConnContext.writeExactEvent,
                },
            );
            errdefer self.event_bus.unsubscribe(channel_copy, sub_id);

            try self.subscriptions.put(channel_copy, sub_id);
        }

        fn unsubscribe(self: *ConnContext, channel: []const u8) void {
            if (self.subscriptions.fetchRemove(channel)) |removed| {
                self.event_bus.unsubscribe(removed.key, removed.value);
                self.allocator.free(removed.key);
            }
        }

        /// Blocking write path for command responses and control frames.
        fn sendWsFrame(self: *ConnContext, opcode: u8, payload: []const u8) !void {
            self.write_mutex.lock();
            defer self.write_mutex.unlock();
            if (self.closed.load(.acquire)) return error.ConnectionClosed;
            try Gateway.sendWsFrame(self.stream, opcode, payload);
        }

        fn sendWsCloseWithCode(self: *ConnContext, code: u16) !void {
            var buf: [2]u8 = undefined;
            std.mem.writeInt(u16, &buf, code, .big);
            try self.sendWsFrame(0x08, &buf);
        }

        fn sendWireResponse(self: *ConnContext, response: Response) !void {
            self.write_mutex.lock();
            defer self.write_mutex.unlock();
            if (self.closed.load(.acquire)) return error.ConnectionClosed;
            try Gateway.sendWireResponseFrame(self.stream, self.allocator, response);
        }

        fn writeExactEvent(ctx: *anyopaque, channel: []const u8, message: []const u8) void {
            const self: *ConnContext = @ptrCast(@alignCast(ctx));
            if (self.closed.load(.acquire)) return;
            if (!self.write_mutex.tryLock()) {
                self.event_bus.recordDrop();
                return;
            }
            defer self.write_mutex.unlock();
            if (self.closed.load(.acquire)) return;
            if (self.auth_required) {
                const state = if (self.auth_state) |*s| s else return;
                if (state.isExpired() or !state.permits(.subscribe, channel)) return;
            }
            const saved = self.stream.write_timeout_ms;
            self.stream.write_timeout_ms = EVENT_SEND_TIMEOUT_MS;
            defer self.stream.write_timeout_ms = saved;
            Gateway.sendWireResponseFrame(self.stream, self.allocator, .{ .event = .{
                .channel = channel,
                .message = message,
            } }) catch |err| self.evictStalled(err);
        }

        /// Stalled-consumer eviction, mirroring the TCP path: mark closed so later
        /// publishes skip this connection at once, shut the socket so the parked
        /// connection thread wakes and runs `connectionDone`. `write_mutex` held.
        fn evictStalled(self: *ConnContext, err: anyerror) void {
            self.closed.store(true, .release);
            self.stream.shutdown();
            self.event_bus.recordEviction();
            std.log.warn("gateway: evicted stalled subscriber ({s})", .{@errorName(err)});
        }
    };
};

fn responseSucceeded(response: Response) bool {
    return switch (response) {
        .err => false,
        else => true,
    };
}

test "IpLimiter enforces the per-IP cap and frees slots on release" {
    const testing = std.testing;
    var limiter = IpLimiter.init(testing.allocator);
    defer limiter.deinit();

    const peer_a = IpLimiter.keyFromAddress(.{ .ip4 = .{ .bytes = .{ 203, 0, 113, 7 }, .port = 50000 } });
    const peer_b = IpLimiter.keyFromAddress(.{ .ip4 = .{ .bytes = .{ 203, 0, 113, 8 }, .port = 50000 } });

    // Two slots per IP: third acquire for the same peer is rejected...
    try testing.expect(limiter.acquire(peer_a, 2));
    try testing.expect(limiter.acquire(peer_a, 2));
    try testing.expect(!limiter.acquire(peer_a, 2));
    // ...but a different peer is unaffected.
    try testing.expect(limiter.acquire(peer_b, 2));
    try testing.expectEqual(@as(u32, 2), limiter.activeCount(peer_a));

    // Releasing a slot re-admits, and draining removes the bucket entirely.
    limiter.release(peer_a);
    try testing.expect(limiter.acquire(peer_a, 2));
    limiter.release(peer_a);
    limiter.release(peer_a);
    limiter.release(peer_b);
    try testing.expectEqual(@as(u32, 0), limiter.activeCount(peer_a));
    try testing.expectEqual(@as(usize, 0), limiter.counts.count());

    // A release for a never-acquired key must be a harmless no-op (fail-open path).
    limiter.release(peer_a);
    try testing.expectEqual(@as(u32, 0), limiter.activeCount(peer_a));
}

test "IpLimiter key normalization: v4 and v4-mapped v6 share a bucket; loopback detected" {
    const testing = std.testing;

    const v4 = IpLimiter.keyFromAddress(.{ .ip4 = .{ .bytes = .{ 192, 0, 2, 1 }, .port = 1234 } });
    const v4_mapped = IpLimiter.keyFromAddress(.{ .ip6 = .{
        .bytes = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 192, 0, 2, 1 },
        .port = 5678,
    } });
    try testing.expectEqualSlices(u8, &v4, &v4_mapped);

    // Loopback: 127.0.0.1, anywhere in 127/8, and ::1 — but not public addresses.
    try testing.expect(IpLimiter.isLoopback(IpLimiter.keyFromAddress(.{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } })));
    try testing.expect(IpLimiter.isLoopback(IpLimiter.keyFromAddress(.{ .ip4 = .{ .bytes = .{ 127, 8, 9, 10 }, .port = 0 } })));
    try testing.expect(IpLimiter.isLoopback(IpLimiter.keyFromAddress(.{ .ip6 = .{
        .bytes = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 },
        .port = 0,
    } })));
    try testing.expect(!IpLimiter.isLoopback(v4));
}

test "gateway allocator-backed response encoder handles payloads over 64 KiB" {
    const testing = std.testing;

    const payload = try testing.allocator.alloc(u8, 70 * 1024);
    defer testing.allocator.free(payload);
    @memset(payload, 'x');

    const encoded = try Gateway.encodeWireResponseAlloc(testing.allocator, .{ .value = payload });
    defer testing.allocator.free(encoded);

    try testing.expectEqual(@as(usize, payload.len + 5), encoded.len);
    try testing.expectEqual(@as(u8, @backingInt(wire.ResponseCode.value)), encoded[0]);
    try testing.expectEqual(@as(u32, @intCast(payload.len)), std.mem.readInt(u32, encoded[1..5], .big));
    try testing.expectEqualSlices(u8, payload, encoded[5..]);
}

test "sendWireResponseFrame handles 65,536-byte payload without u16 header overflow" {
    const testing = std.testing;

    const listen_addr = try core.compat.net.Address.parseIp("127.0.0.1", 0);
    var listener = try listen_addr.listen(.{ .reuse_address = true });
    defer listener.deinit();

    const bound_port = listener.inner.socket.address.getPort();

    const SenderCtx = struct {
        listener: *core.compat.net.ServerCompat,
        alloc: std.mem.Allocator,

        fn run(ctx: @This()) void {
            var conn = ctx.listener.accept() catch return;
            defer conn.stream.close();

            // 1. Value of 65,531 bytes -> encoded WormWire response is 5 + 65,531 = 65,536 bytes,
            // which fits in frame_buf[10..] (65,536 bytes) and exercises the >65,535 64-bit WS length branch.
            const exact_frame_val = ctx.alloc.alloc(u8, 65536 - 5) catch return;
            defer ctx.alloc.free(exact_frame_val);
            @memset(exact_frame_val, 'a');
            Gateway.sendWireResponseFrame(&conn.stream, ctx.alloc, .{ .value = exact_frame_val }) catch return;

            // 2. Value of 65,536 bytes -> encoded WormWire response is 65,541 bytes,
            // which exceeds frame_buf[10..] and exercises the allocator fallback + sendWsFrame.
            const exact_val_64k = ctx.alloc.alloc(u8, 65536) catch return;
            defer ctx.alloc.free(exact_val_64k);
            @memset(exact_val_64k, 'b');
            Gateway.sendWireResponseFrame(&conn.stream, ctx.alloc, .{ .value = exact_val_64k }) catch return;
        }
    };

    const thread = try std.Thread.spawn(.{}, SenderCtx.run, .{SenderCtx{
        .listener = &listener,
        .alloc = testing.allocator,
    }});
    defer thread.join();

    const connect_addr = core.compat.net.Address.initIp4(.{ 127, 0, 0, 1 }, bound_port);
    var client = try core.compat.net.tcpConnectToAddress(connect_addr);
    defer client.close();

    // Verify frame 1 (encoded WormWire payload == 65,536 bytes)
    const ws_frame1 = Gateway.readWsFrame(&client, testing.allocator, WS_MAX_PAYLOAD) orelse return error.TestUnexpectedResult;
    defer if (ws_frame1.allocated) testing.allocator.free(ws_frame1.payload);
    try testing.expectEqual(@as(u4, 0x02), ws_frame1.opcode);
    try testing.expectEqual(@as(usize, 65536), ws_frame1.payload.len);
    try testing.expectEqual(@as(u8, @backingInt(wire.ResponseCode.value)), ws_frame1.payload[0]);
    try testing.expectEqual(@as(u32, 65531), std.mem.readInt(u32, ws_frame1.payload[1..5], .big));

    // Verify frame 2 (value payload == 65,536 bytes, encoded WormWire payload == 65,541 bytes)
    const ws_frame2 = Gateway.readWsFrame(&client, testing.allocator, WS_MAX_PAYLOAD) orelse return error.TestUnexpectedResult;
    defer if (ws_frame2.allocated) testing.allocator.free(ws_frame2.payload);
    try testing.expectEqual(@as(u4, 0x02), ws_frame2.opcode);
    try testing.expectEqual(@as(usize, 65536 + 5), ws_frame2.payload.len);
    try testing.expectEqual(@as(u8, @backingInt(wire.ResponseCode.value)), ws_frame2.payload[0]);
    try testing.expectEqual(@as(u32, 65536), std.mem.readInt(u32, ws_frame2.payload[1..5], .big));
}
