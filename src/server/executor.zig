//! Shared command executor — used by both tcp.zig (thread pool) and uring.zig (io_uring).
//! Decouples command dispatch from the transport layer.

const std = @import("std");
const core = @import("../core/mod.zig");
const storage = @import("../storage/mod.zig");
const event = @import("../event/mod.zig");
const cluster_mod = @import("../cluster/mod.zig");
const procedures = @import("../procedures/mod.zig");

const Store = storage.Store;
const EventBus = event.EventBus;
const Command = core.types.Command;
const Response = core.types.Response;
const Cluster = cluster_mod.Cluster;
const NamespaceRegistry = @import("../vector/index.zig").NamespaceRegistry;
const vector_ops = @import("../procedures/vector_ops.zig");
const Metric = @import("../vector/metric.zig").Metric;
const auth = @import("auth.zig");
const AuthMintConfig = procedures.context.AuthMintConfig;
const ServerMetrics = @import("metrics.zig").ServerMetrics;

/// Execute context — bundles the dependencies needed for command execution.
pub const ExecContext = struct {
    allocator: std.mem.Allocator,
    store: *Store,
    event_bus: *EventBus,
    cluster: ?*Cluster,
    /// Per-namespace HNSW index registry (optional). Procedures that do
    /// vector search consult this first; null → BQ or brute-force paths.
    vector_registry: ?*NamespaceRegistry = null,
    /// Authorization decision supplied by the calling transport. Defaults to `.trusted` so
    /// internal/replicated callers and existing tests bypass checks; every CLIENT-facing
    /// transport MUST set a non-trusted value (`.enforce`/`.disabled`) explicitly.
    auth: auth.AuthContext = .trusted,
    /// Optional server-side SCT minting config for auth_mint_scoped.
    auth_mint: ?AuthMintConfig = null,
    /// Shared process/transport liveness counters surfaced by STATUS.
    metrics: ?*ServerMetrics = null,
};

/// Execute a command, returning the response.
/// Pure dispatch — no transport, no connection state.
pub fn execute(ctx: ExecContext, cmd: Command) !Response {
    // Unified authorization chokepoint — every transport funnels through here. `.trusted`
    // (internal/replicated) and `.disabled` (explicit per-transport opt-out) bypass checks;
    // `.enforce` runs the capability check for protected commands, while public commands
    // (STATUS/CLUSTER_*/AUTH → no operation) always pass.
    switch (ctx.auth) {
        .trusted, .disabled, .optional => {},
        .enforce => |maybe_state| {
            if (auth.operationForCommand(cmd) != null) {
                const state = maybe_state orelse return Response{ .err = "auth required" };
                if (state.isExpired()) return Response{ .err = "auth required" };
                if (!auth.commandPermittedUnion(state, cmd)) return Response{ .err = "permission denied" };
            }
        },
    }

    return switch (cmd) {
        .get => |key| blk: {
            const value = ctx.store.getValueDupe(key, ctx.allocator) catch {
                break :blk Response{ .err = "out of memory" };
            };
            break :blk .{ .value = value };
        },
        .set => |params| blk: {
            ctx.store.set(params.key, params.value, params.worm) catch |err| {
                break :blk switch (err) {
                    error.WormViolation => Response{ .err = try ctx.allocator.dupe(u8, "WORM violation: key is immutable") },
                    else => err,
                };
            };
            if (ctx.store.vector_registry == null) {
                if (ctx.vector_registry) |reg| {
                    if (reg.mayMatchFast(params.key)) {
                        ctx.store.syncVectorSetWithRegistry(reg, params.key, params.value, params.worm, @intCast(core.compat.nowMs()));
                    }
                }
            }

            if (ctx.cluster) |cluster| {
                cluster.replicateWrite(params.key, params.value, params.worm) catch |err| {
                    std.log.warn("replication failed after local commit: {s}", .{@errorName(err)});
                };
            }

            break :blk .ok;
        },
        .delete => |key| blk: {
            ctx.store.delete(key) catch |err| {
                break :blk switch (err) {
                    error.WormViolation => Response{ .err = try ctx.allocator.dupe(u8, "WORM violation: key is immutable") },
                    else => err,
                };
            };
            if (ctx.store.vector_registry == null) {
                if (ctx.vector_registry) |reg| {
                    if (reg.mayMatchFast(key)) {
                        ctx.store.syncVectorDeleteWithRegistry(reg, key);
                    }
                }
            }

            if (ctx.cluster) |cluster| {
                cluster.replicateDelete(key) catch |err| {
                    std.log.warn("replication failed after local commit: {s}", .{@errorName(err)});
                };
            }

            break :blk .ok;
        },
        .status => blk: {
            const key_count = ctx.store.count();
            const wal_size = ctx.store.walSize() catch 0;
            const ms = if (ctx.metrics) |metrics| metrics.snapshot() else ServerMetrics.emptySnapshot();

            if (ctx.cluster) |cluster| {
                const s = cluster.status();
                const payload = try std.fmt.allocPrint(
                    ctx.allocator,
                    "keys={d}\nwal_size={d}\ncluster_nodes={d}\ncluster_alive={d}\ncluster_suspected={d}\ncluster_dead={d}\nreplication_factor={d}\nproof_checkpoint_records={d}\nproof_witness_records={d}\nproof_last_verified_ms={d}\nanti_entropy_mode={s}\nserver_started_ms={d}\nstatus_generated_ms={d}\ntcp_connections_active={d}\ntcp_commands_in_flight={d}\ntcp_commands_completed={d}\ntcp_commands_succeeded={d}\ntcp_last_successful_command_completed_ms={d}\ntcp_connection_queue_depth={d}\ngateway_connections_active={d}\ngateway_websocket_connections_active={d}\ngateway_threads_active={d}\ngateway_commands_in_flight={d}\ngateway_commands_completed={d}\ngateway_commands_succeeded={d}\ngateway_last_successful_command_completed_ms={d}\ngateway_per_ip_rejections={d}\nevent_bus_channels={d}\nevent_bus_subscribers={d}\nevent_bus_publishes={d}\nevent_bus_drops={d}\nevent_bus_evictions={d}\n",
                    .{
                        key_count,
                        wal_size,
                        s.total_nodes,
                        s.alive_nodes,
                        s.suspected_nodes,
                        s.dead_nodes,
                        s.replication_factor,
                        s.proof_checkpoint_records,
                        s.proof_witness_records,
                        s.proof_last_verified_ms,
                        s.anti_entropy_mode,
                        ms.started_ms,
                        ms.status_generated_ms,
                        ms.tcp_connections_active,
                        ms.tcp_commands_in_flight,
                        ms.tcp_commands_completed,
                        ms.tcp_commands_succeeded,
                        ms.tcp_last_successful_command_completed_ms,
                        ms.tcp_connection_queue_depth,
                        ms.gateway_connections_active,
                        ms.gateway_websocket_connections_active,
                        ms.gateway_threads_active,
                        ms.gateway_commands_in_flight,
                        ms.gateway_commands_completed,
                        ms.gateway_commands_succeeded,
                        ms.gateway_last_successful_command_completed_ms,
                        ms.gateway_per_ip_rejections,
                        ctx.event_bus.channelCount(),
                        ctx.event_bus.subscriberCount(),
                        ctx.event_bus.publishCount(),
                        ctx.event_bus.dropCount(),
                        ctx.event_bus.evictionCount(),
                    },
                );
                break :blk Response{ .value = payload };
            }

            const payload = try std.fmt.allocPrint(
                ctx.allocator,
                "keys={d}\nwal_size={d}\ncluster_enabled=0\nserver_started_ms={d}\nstatus_generated_ms={d}\ntcp_connections_active={d}\ntcp_commands_in_flight={d}\ntcp_commands_completed={d}\ntcp_commands_succeeded={d}\ntcp_last_successful_command_completed_ms={d}\ntcp_connection_queue_depth={d}\ngateway_connections_active={d}\ngateway_websocket_connections_active={d}\ngateway_threads_active={d}\ngateway_commands_in_flight={d}\ngateway_commands_completed={d}\ngateway_commands_succeeded={d}\ngateway_last_successful_command_completed_ms={d}\ngateway_per_ip_rejections={d}\nevent_bus_channels={d}\nevent_bus_subscribers={d}\nevent_bus_publishes={d}\nevent_bus_drops={d}\nevent_bus_evictions={d}\n",
                .{
                    key_count,
                    wal_size,
                    ms.started_ms,
                    ms.status_generated_ms,
                    ms.tcp_connections_active,
                    ms.tcp_commands_in_flight,
                    ms.tcp_commands_completed,
                    ms.tcp_commands_succeeded,
                    ms.tcp_last_successful_command_completed_ms,
                    ms.tcp_connection_queue_depth,
                    ms.gateway_connections_active,
                    ms.gateway_websocket_connections_active,
                    ms.gateway_threads_active,
                    ms.gateway_commands_in_flight,
                    ms.gateway_commands_completed,
                    ms.gateway_commands_succeeded,
                    ms.gateway_last_successful_command_completed_ms,
                    ms.gateway_per_ip_rejections,
                    ctx.event_bus.channelCount(),
                    ctx.event_bus.subscriberCount(),
                    ctx.event_bus.publishCount(),
                    ctx.event_bus.dropCount(),
                    ctx.event_bus.evictionCount(),
                },
            );
            break :blk Response{ .value = payload };
        },
        .cluster_status => blk: {
            if (ctx.cluster) |cluster| {
                const s = cluster.status();
                const payload = try std.fmt.allocPrint(
                    ctx.allocator,
                    "cluster_enabled=1\ncluster_nodes={d}\ncluster_alive={d}\ncluster_suspected={d}\ncluster_dead={d}\nreplication_factor={d}\nproof_checkpoint_records={d}\nproof_witness_records={d}\nproof_last_verified_ms={d}\nanti_entropy_mode={s}\n",
                    .{
                        s.total_nodes,
                        s.alive_nodes,
                        s.suspected_nodes,
                        s.dead_nodes,
                        s.replication_factor,
                        s.proof_checkpoint_records,
                        s.proof_witness_records,
                        s.proof_last_verified_ms,
                        s.anti_entropy_mode,
                    },
                );
                break :blk Response{ .value = payload };
            }

            const payload = try ctx.allocator.dupe(
                u8,
                "cluster_enabled=0\ncluster_nodes=0\ncluster_alive=0\ncluster_suspected=0\ncluster_dead=0\nproof_checkpoint_records=0\nproof_witness_records=0\nproof_last_verified_ms=0\nanti_entropy_mode=disabled\n",
            );
            break :blk Response{ .value = payload };
        },
        .cluster_peers => blk: {
            if (ctx.cluster) |cluster| {
                const payload = try cluster.peerList(ctx.allocator);
                break :blk Response{ .value = payload };
            }
            const payload = try ctx.allocator.dupe(u8, "self_mesh_ip=0.0.0.0\nself_port=0\n---\n");
            break :blk Response{ .value = payload };
        },
        .subscribe => |params| blk: {
            _ = params;
            break :blk .ok;
        },
        .unsubscribe => |channel| blk: {
            _ = channel;
            break :blk .ok;
        },
        .publish => |params| blk: {
            try ctx.event_bus.publish(params.channel, params.message);
            break :blk .ok;
        },
        .exec => |params| blk: {
            const proc_fn = procedures.registry.lookup(params.procedure) orelse {
                break :blk Response{ .err = try ctx.allocator.dupe(u8, "unknown procedure") };
            };
            var proc_ctx = procedures.context.Ctx.initWithAuth(
                ctx.store,
                params.args,
                ctx.allocator,
                ctx.auth,
                ctx.auth_mint,
                ctx.cluster,
                ctx.event_bus,
                ctx.vector_registry,
            );
            defer proc_ctx.deinit(); // auto-unlock all shard locks
            const result = proc_fn(&proc_ctx) catch |e| switch (e) {
                // Key-scope denial inside the procedure (Ctx.requireKey/requirePrefix):
                // same response as the wire-level capability gate above.
                error.PermissionDenied => break :blk Response{ .err = "permission denied" },
                else => break :blk Response{ .err = try ctx.allocator.dupe(u8, @errorName(e)) },
            };
            break :blk result;
        },
        .save => blk: {
            ctx.store.save() catch |err| {
                break :blk Response{ .err = try ctx.allocator.dupe(u8, @errorName(err)) };
            };
            break :blk .ok;
        },
        .auth => {
            // AUTH is handled at the connection/gateway layer, not the executor.
            // If it reaches here, the transport didn't intercept it.
            return Response{ .err = "AUTH must be sent over gateway" };
        },
        .vinsert => |params| blk: {
            const metric_enum = Metric.fromStr(params.metric) orelse {
                break :blk Response{ .err = try ctx.allocator.dupe(u8, "vinsert: unknown metric (use cosine|dot|l2)") };
            };
            vector_ops.applyVinsert(
                ctx.store,
                ctx.cluster,
                ctx.event_bus,
                ctx.vector_registry,
                ctx.allocator,
                .{
                    .key = params.key,
                    .vector = params.vector,
                    .worm = params.worm,
                    .namespace = params.namespace,
                    .metric = metric_enum,
                    .timestamp = params.timestamp,
                    .replicate = true, // client-originated → propagate
                    .is_async = params.is_async,
                },
            ) catch |err| {
                break :blk switch (err) {
                    error.InvalidVectorBytes => Response{ .err = try ctx.allocator.dupe(u8, "vinsert: invalid vector bytes (must be non-empty, len % 4 == 0)") },
                    error.KeyMissingNamespace => Response{ .err = try ctx.allocator.dupe(u8, "vinsert: key outside its declared namespace") },
                    error.WormViolation => Response{ .err = try ctx.allocator.dupe(u8, "WORM violation: vector key is immutable") },
                    else => Response{ .err = try ctx.allocator.dupe(u8, @errorName(err)) },
                };
            };
            break :blk .ok;
        },
        .vdelete => |params| blk: {
            vector_ops.applyVdelete(
                ctx.store,
                ctx.cluster,
                ctx.event_bus,
                ctx.vector_registry,
                ctx.allocator,
                params.key,
                params.namespace,
                true, // client-originated → propagate
            ) catch |err| {
                break :blk switch (err) {
                    error.WormViolation => Response{ .err = try ctx.allocator.dupe(u8, "WORM violation: vector key is immutable") },
                    else => Response{ .err = try ctx.allocator.dupe(u8, @errorName(err)) },
                };
            };
            break :blk .ok;
        },
        .vbulkinsert => |params| blk: {
            const metric_enum = Metric.fromStr(params.metric) orelse {
                break :blk Response{ .err = try ctx.allocator.dupe(u8, "vbulkinsert: unknown metric (use cosine|dot|l2)") };
            };
            vector_ops.applyVbulkinsert(
                ctx.store,
                ctx.cluster,
                ctx.event_bus,
                ctx.vector_registry,
                ctx.allocator,
                params.namespace,
                metric_enum,
                params.worm,
                params.is_async,
                params.items,
                true, // client-originated → propagate
            ) catch |err| {
                // applyVbulkinsert skips invalid/oversized items internally; the only error it
                // surfaces is the namespace-confinement check (#15).
                const msg: []const u8 = if (err == error.KeyMissingNamespace)
                    "vbulkinsert: item key outside its declared namespace"
                else
                    @errorName(err);
                break :blk Response{ .err = try ctx.allocator.dupe(u8, msg) };
            };
            break :blk .ok;
        },
        .vrabitq_install => |params| blk: {
            // Peer-side install. The leader's `EXEC vrabitq` is the only
            // path that emits this frame, and it has already validated
            // the dim / namespace lifecycle. A peer applying it picks
            // up the metric from the namespace's existing index, or
            // defaults to L2 if the namespace hasn't been touched yet
            // (the only case RaBitQ is meaningful for today).
            const inferred_metric: Metric = if (ctx.vector_registry) |reg|
                if (reg.get(params.namespace)) |idx| idx.metric else Metric.l2
            else
                Metric.l2;
            vector_ops.applyVrabitqInstall(ctx.vector_registry, .{
                .namespace = params.namespace,
                .dim = params.dim,
                .seed = params.seed,
                .centroid_bytes = params.centroid,
                .rotation_bytes = params.rotation,
                .metric = inferred_metric,
            }) catch |err| {
                break :blk Response{ .err = try ctx.allocator.dupe(u8, @errorName(err)) };
            };
            break :blk .ok;
        },
    };
}

test "STATUS surfaces liveness and event bus counters" {
    const testing = std.testing;
    var store = try Store.init(testing.allocator, .{ .persistence = .none });
    defer store.deinit();
    var bus = EventBus.init(testing.allocator);
    defer bus.deinit();

    var metrics = ServerMetrics.init();
    metrics.beginTcpConnection();
    metrics.beginTcpCommand();
    metrics.completeTcpCommand(true);
    metrics.endTcpCommand();
    metrics.setTcpConnectionQueueDepth(2);
    metrics.beginGatewayThread();
    metrics.beginGatewayWebSocket();
    metrics.beginGatewayCommand();
    metrics.completeGatewayCommand(true);
    metrics.endGatewayCommand();

    const Capture = struct {
        fn write(_: *anyopaque, _: []const u8) void {}
    };
    _ = try bus.subscribe("ops", Capture.write, @ptrCast(&metrics));
    try bus.publish("ops", "{}");

    const resp = try execute(.{
        .allocator = testing.allocator,
        .store = &store,
        .event_bus = &bus,
        .cluster = null,
        .metrics = &metrics,
    }, .status);
    defer if (resp.value) |value| testing.allocator.free(value);
    try testing.expect(resp == .value);
    const value = resp.value.?;
    try testing.expect(std.mem.containsAtLeast(u8, value, 1, "tcp_connections_active=1\n"));
    try testing.expect(std.mem.containsAtLeast(u8, value, 1, "tcp_commands_completed=1\n"));
    try testing.expect(std.mem.containsAtLeast(u8, value, 1, "tcp_commands_succeeded=1\n"));
    try testing.expect(std.mem.containsAtLeast(u8, value, 1, "tcp_connection_queue_depth=2\n"));
    try testing.expect(std.mem.containsAtLeast(u8, value, 1, "gateway_connections_active=1\n"));
    try testing.expect(std.mem.containsAtLeast(u8, value, 1, "gateway_websocket_connections_active=1\n"));
    try testing.expect(std.mem.containsAtLeast(u8, value, 1, "gateway_commands_completed=1\n"));
    try testing.expect(std.mem.containsAtLeast(u8, value, 1, "event_bus_channels=1\n"));
    try testing.expect(std.mem.containsAtLeast(u8, value, 1, "event_bus_subscribers=1\n"));
    try testing.expect(std.mem.containsAtLeast(u8, value, 1, "event_bus_publishes=1\n"));
    try testing.expect(std.mem.containsAtLeast(u8, value, 1, "event_bus_drops=0\n"));
}

test "executor auth gate: enforce blocks unauthenticated writes, public passes, disabled/trusted bypass" {
    const testing = std.testing;
    var store = try Store.init(testing.allocator, .{ .persistence = .none });
    defer store.deinit();
    var bus = EventBus.init(testing.allocator);
    defer bus.deinit();

    const base = ExecContext{
        .allocator = testing.allocator,
        .store = &store,
        .event_bus = &bus,
        .cluster = null,
    };
    const set_cmd = Command{ .set = .{ .key = "k", .value = "v" } };

    // .enforce(null): protected SET rejected, nothing written.
    {
        var ctx = base;
        ctx.auth = .{ .enforce = null };
        const resp = try execute(ctx, set_cmd);
        try testing.expect(resp == .err);
        try testing.expectEqualStrings("auth required", resp.err);
        try testing.expectEqual(@as(usize, 0), store.count());
    }
    // .enforce(null): public STATUS passes.
    {
        var ctx = base;
        ctx.auth = .{ .enforce = null };
        const resp = try execute(ctx, .status);
        try testing.expect(resp == .value);
        if (resp.value) |v| testing.allocator.free(v);
    }
    // .disabled bypass: SET applies.
    {
        var ctx = base;
        ctx.auth = .disabled;
        try testing.expect(try execute(ctx, set_cmd) == .ok);
        try testing.expectEqual(@as(usize, 1), store.count());
    }
    // .trusted (the default) bypass: SET applies.
    {
        try testing.expect(try execute(base, Command{ .set = .{ .key = "k2", .value = "v2" } }) == .ok);
        try testing.expectEqual(@as(usize, 2), store.count());
    }
    // .enforce(state): capability honored — outside prefix denied, inside allowed.
    {
        const state = auth.TokenState{
            .subject = "u",
            .iat = 0,
            .exp = std.math.maxInt(u64),
            .jti = 0,
            .capabilities = &[_]auth.Capability{
                .{ .op = .set, .match_type = .prefix, .pattern = "ok:" },
            },
        };
        var ctx = base;
        ctx.auth = .{ .enforce = &state };
        const denied = try execute(ctx, Command{ .set = .{ .key = "no:1", .value = "v" } });
        try testing.expect(denied == .err);
        try testing.expectEqualStrings("permission denied", denied.err);
        try testing.expect(try execute(ctx, Command{ .set = .{ .key = "ok:1", .value = "v" } }) == .ok);
    }
}

test "SAVE requires universal admin authority before reaching storage" {
    const testing = std.testing;
    var store = try Store.init(testing.allocator, .{ .persistence = .none });
    defer store.deinit();
    var bus = EventBus.init(testing.allocator);
    defer bus.deinit();
    var ctx = ExecContext{ .allocator = testing.allocator, .store = &store, .event_bus = &bus, .cluster = null, .auth = .{ .enforce = null } };
    try testing.expectEqualStrings("auth required", (try execute(ctx, .save)).err);
    const denied_caps = [_]auth.Capability{
        .{ .op = .set, .match_type = .wildcard, .pattern = "" },
        .{ .op = .exec, .match_type = .exact, .pattern = "SAVE" },
        .{ .op = .all, .match_type = .prefix, .pattern = "tenant:" },
        .{ .op = .all, .match_type = .exact, .pattern = "" },
    };
    var state = auth.TokenState{ .subject = "test", .iat = 0, .exp = std.math.maxInt(u64), .jti = 0, .capabilities = &.{} };
    ctx.auth = .{ .enforce = &state };
    for (&denied_caps) |*cap| {
        state.capabilities = @as([*]const auth.Capability, @ptrCast(cap))[0..1];
        try testing.expectEqualStrings("permission denied", (try execute(ctx, .save)).err);
    }
    state.capabilities = &.{.{ .op = .all, .match_type = .wildcard, .pattern = "" }};
    try testing.expect(try execute(ctx, .save) == .ok);
    ctx.auth = .trusted;
    try testing.expect(try execute(ctx, .save) == .ok);
    ctx.auth = .disabled;
    try testing.expect(try execute(ctx, .save) == .ok);
}

test "EXEC key scope: procedures authorize the keys they touch, not just their name" {
    const testing = std.testing;
    var store = try Store.init(testing.allocator, .{ .persistence = .none });
    defer store.deinit();
    var bus = EventBus.init(testing.allocator);
    defer bus.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const base = ExecContext{
        .allocator = arena_state.allocator(),
        .store = &store,
        .event_bus = &bus,
        .cluster = null,
    };

    // Token: may run any procedure, but only owns tenant:a:*.
    const caps = [_]auth.Capability{
        .{ .op = .exec, .match_type = .wildcard, .pattern = "" },
        .{ .op = .get, .match_type = .prefix, .pattern = "tenant:a:" },
        .{ .op = .set, .match_type = .prefix, .pattern = "tenant:a:" },
    };
    const state = auth.TokenState{ .subject = "a", .iat = 0, .exp = std.math.maxInt(u64), .jti = 0, .capabilities = &caps };
    var ctx = base;
    ctx.auth = .{ .enforce = &state };

    try store.set("tenant:b:secret", "42", false);

    // increment inside scope works; outside scope is denied and leaves the key untouched.
    const ok = try execute(ctx, Command{ .exec = .{ .procedure = "increment", .args = &.{"tenant:a:counter"} } });
    try testing.expect(ok == .value);
    const denied = try execute(ctx, Command{ .exec = .{ .procedure = "increment", .args = &.{"tenant:b:secret"} } });
    try testing.expect(denied == .err);
    try testing.expectEqualStrings("permission denied", denied.err);
    try testing.expect(store.getUnsafe("tenant:b:secret") != null);
    try testing.expectEqualStrings("42", store.getUnsafe("tenant:b:secret").?.value);

    // scan: a range read needs a covering prefix capability.
    const scan_ok = try execute(ctx, Command{ .exec = .{ .procedure = "scan", .args = &.{"tenant:a:"} } });
    try testing.expect(scan_ok == .value);
    const scan_denied = try execute(ctx, Command{ .exec = .{ .procedure = "scan", .args = &.{"tenant:"} } });
    try testing.expect(scan_denied == .err);
    try testing.expectEqualStrings("permission denied", scan_denied.err);
    const scan_all_denied = try execute(ctx, Command{ .exec = .{ .procedure = "scan", .args = &.{""} } });
    try testing.expect(scan_all_denied == .err);

    // kv_get / kv_put / transfer honor the same scope.
    const get_denied = try execute(ctx, Command{ .exec = .{ .procedure = "kv_get", .args = &.{"tenant:b:secret"} } });
    try testing.expectEqualStrings("permission denied", get_denied.err);
    const put_denied = try execute(ctx, Command{ .exec = .{ .procedure = "kv_put", .args = &.{ "tenant:b:x", "1" } } });
    try testing.expectEqualStrings("permission denied", put_denied.err);
    try testing.expect(store.getUnsafe("tenant:b:x") == null);
    const xfer_denied = try execute(ctx, Command{ .exec = .{ .procedure = "transfer", .args = &.{ "tenant:a:counter", "tenant:b:secret", "1" } } });
    try testing.expectEqualStrings("permission denied", xfer_denied.err);

    // vnsdrop (admin-ish) is denied without delete authority over the namespace.
    const drop_denied = try execute(ctx, Command{ .exec = .{ .procedure = "vnsdrop", .args = &.{ "tenant:a:", "1" } } });
    try testing.expectEqualStrings("permission denied", drop_denied.err);

    // Trusted callers (replication, maintenance) are unaffected.
    const trusted = try execute(base, Command{ .exec = .{ .procedure = "scan", .args = &.{""} } });
    try testing.expect(trusted == .value);
}

test "executor auth gate: expired SCT rejects protected commands and allows public commands" {
    const testing = std.testing;
    var store = try Store.init(testing.allocator, .{ .persistence = .none });
    defer store.deinit();
    var bus = EventBus.init(testing.allocator);
    defer bus.deinit();

    try store.set("k1", "v1", false);

    const base = ExecContext{
        .allocator = testing.allocator,
        .store = &store,
        .event_bus = &bus,
        .cluster = null,
    };

    const all_caps = [_]auth.Capability{
        .{ .op = .all, .match_type = .wildcard, .pattern = "" },
    };

    const now: u64 = @intCast(@divFloor(core.compat.nowMs(), 1000));

    // Boundary: exp == now is expired (matches TokenState.isExpired(): now >= exp).
    const boundary_expired = auth.TokenState{
        .subject = "alice",
        .iat = now - 60,
        .exp = now,
        .jti = 1,
        .capabilities = &all_caps,
    };
    var expired_ctx = base;
    expired_ctx.auth = .{ .enforce = &boundary_expired };

    // Protected commands (get, set, delete, exec) must be rejected with "auth required".
    const get_resp = try execute(expired_ctx, Command{ .get = "k1" });
    try testing.expect(get_resp == .err);
    try testing.expectEqualStrings("auth required", get_resp.err);

    const set_resp = try execute(expired_ctx, Command{ .set = .{ .key = "k2", .value = "v2" } });
    try testing.expect(set_resp == .err);
    try testing.expectEqualStrings("auth required", set_resp.err);
    try testing.expect(store.getUnsafe("k2") == null);

    const del_resp = try execute(expired_ctx, Command{ .delete = "k1" });
    try testing.expect(del_resp == .err);
    try testing.expectEqualStrings("auth required", del_resp.err);
    try testing.expect(store.getUnsafe("k1") != null);

    const exec_resp = try execute(expired_ctx, Command{ .exec = .{ .procedure = "increment", .args = &.{"counter"} } });
    try testing.expect(exec_resp == .err);
    try testing.expectEqualStrings("auth required", exec_resp.err);
    try testing.expect(store.getUnsafe("counter") == null);

    // Public command (STATUS) still succeeds even with an expired token.
    const status_resp = try execute(expired_ctx, .status);
    try testing.expect(status_resp == .value);
    if (status_resp.value) |v| testing.allocator.free(v);

    // Valid token (exp == now + 60) succeeds for protected commands.
    const valid_state = auth.TokenState{
        .subject = "alice",
        .iat = now,
        .exp = now + 60,
        .jti = 2,
        .capabilities = &all_caps,
    };
    var valid_ctx = base;
    valid_ctx.auth = .{ .enforce = &valid_state };

    const valid_get = try execute(valid_ctx, Command{ .get = "k1" });
    try testing.expect(valid_get == .value);
    if (valid_get.value) |v| testing.allocator.free(v);

    try testing.expect(try execute(valid_ctx, Command{ .set = .{ .key = "k2", .value = "v2" } }) == .ok);
    try testing.expect(store.getUnsafe("k2") != null);
    try testing.expect(try execute(valid_ctx, Command{ .delete = "k2" }) == .ok);
    try testing.expect(store.getUnsafe("k2") == null);
}
