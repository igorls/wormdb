//! Procedure Context — ergonomic API for writing stored procedures.
//!
//! Wraps Store + args + allocator into a high-level interface that eliminates
//! boilerplate for argument parsing, locking, integer conversion, and responses.
//!
//! Usage:
//!   pub fn execute(ctx: *Ctx) Ctx.Result {
//!       const from = ctx.arg(0) orelse return ctx.err("missing from");
//!       const amt = ctx.argInt(i64, 1) orelse return ctx.err("bad amt");
//!       ctx.lockKey(from);
//!       const bal = ctx.getInt(i64, from) orelse 0;
//!       ctx.setInt(from, bal + amt);
//!       return ctx.valueInt(bal + amt);
//!   }

const std = @import("std");
const compat = @import("../core/compat.zig");
const Store = @import("../storage/store.zig").Store;
const Response = @import("../core/types.zig").Response;
/// Only an optional pointer to this type is ever held. On a narrow-atomics target the cluster
/// graph is excluded (it needs meshguard's locks and sockets), so the name resolves to a stub
/// whose methods refuse rather than silently do nothing. Native is unchanged.
const Cluster = if (@import("../core/compat.zig").wasm_target) @import("../core/compat.zig").ClusterStub else @import("../cluster/mod.zig").Cluster;
const EventBus = @import("../event/mod.zig").EventBus;
const NamespaceRegistry = @import("../vector/index.zig").NamespaceRegistry;
const auth = @import("../server/auth.zig");

const shardIndexFn = @import("../storage/store.zig").shardIndex;

pub const AuthMintConfig = struct {
    secret_key: *const [64]u8,
    default_ttl_s: u64,
    max_ttl_s: u64,
};

pub const Ctx = struct {
    store: *Store,
    args: []const []const u8,
    allocator: std.mem.Allocator,
    /// Authenticated identity (SCT subject). Null if unauthenticated.
    _identity: ?[]const u8,
    /// Full auth decision for namespace-aware procedures. Defaults to
    /// trusted so unit tests and internal callers preserve existing behavior.
    auth_context: auth.AuthContext = .trusted,
    /// Optional signing config for auth_mint_scoped.
    auth_mint: ?AuthMintConfig = null,
    /// Cluster handle — when present, `setDurable`/`setDurableWorm` replicate
    /// their writes to peers (matches wire-level SET semantics). Null in
    /// single-node mode or tests.
    cluster: ?*Cluster = null,
    /// Event bus for pub/sub emission from procedures. Null in tests.
    event_bus: ?*EventBus = null,
    /// Per-namespace HNSW index registry. Null → procedures fall back to
    /// BQ prefilter or brute-force search. See src/vector/index.zig.
    vector_registry: ?*NamespaceRegistry = null,

    // Lock tracking — max 16 distinct shards per procedure.
    // lockKey/lockKeys records shard indices here so they auto-unlock on deinit().
    locked_shards: [MAX_LOCKS]usize = undefined,
    lock_count: usize = 0,

    // Scratch buffers for setInt/fmt/valueInt — avoids heap allocation.
    int_buf: [32]u8 = undefined,
    fmt_buf: [512]u8 = undefined,

    const MAX_LOCKS = 16;

    pub const Result = Response;
    pub const NamespaceAccess = enum { read, write, delete };

    /// Held-lock snapshot. Returned by saveAndReleaseAllHeldShards so the
    /// procedure can re-acquire after an operation (store.set + replicate)
    /// that briefly needs no locks held.
    pub const HeldLocks = struct {
        indices: [MAX_LOCKS]usize,
        count: usize,
    };

    /// Initialize a context for a single procedure call.
    pub fn init(
        store: *Store,
        args: []const []const u8,
        allocator: std.mem.Allocator,
        id: ?[]const u8,
        cluster: ?*Cluster,
        event_bus: ?*EventBus,
        vector_registry: ?*NamespaceRegistry,
    ) Ctx {
        return .{
            .store = store,
            .args = args,
            .allocator = allocator,
            ._identity = id,
            .cluster = cluster,
            .event_bus = event_bus,
            .vector_registry = vector_registry,
        };
    }

    pub fn initWithAuth(
        store: *Store,
        args: []const []const u8,
        allocator: std.mem.Allocator,
        auth_context: auth.AuthContext,
        auth_mint: ?AuthMintConfig,
        cluster: ?*Cluster,
        event_bus: ?*EventBus,
        vector_registry: ?*NamespaceRegistry,
    ) Ctx {
        return .{
            .store = store,
            .args = args,
            .allocator = allocator,
            ._identity = auth_context.identity(),
            .auth_context = auth_context,
            .auth_mint = auth_mint,
            .cluster = cluster,
            .event_bus = event_bus,
            .vector_registry = vector_registry,
        };
    }

    /// Release all shard locks acquired during this procedure.
    /// Safe to call mid-procedure before running lock-free helpers (`getCopy`/`scan`).
    pub fn unlockAll(self: *Ctx) void {
        // Unlock in reverse order for proper nesting
        while (self.lock_count > 0) {
            self.lock_count -= 1;
            self.store.shards[self.locked_shards[self.lock_count]].mutex.unlock();
        }
    }

    /// Release all shard locks acquired during this procedure.
    /// Called automatically by the executor after the procedure returns.
    pub fn deinit(self: *Ctx) void {
        self.unlockAll();
    }

    // ╔═══════════════════════════════════════════════╗
    // ║  Arguments                                     ║
    // ╚═══════════════════════════════════════════════╝

    /// Get argument by index, or null if out of bounds.
    pub fn arg(self: *const Ctx, index: usize) ?[]const u8 {
        if (index >= self.args.len) return null;
        return self.args[index];
    }

    /// Get argument as an integer, or null if missing or not parseable.
    pub fn argInt(self: *const Ctx, comptime T: type, index: usize) ?T {
        const val = self.arg(index) orelse return null;
        return std.fmt.parseInt(T, val, 10) catch null;
    }

    /// Number of arguments passed to this procedure.
    pub fn argCount(self: *const Ctx) usize {
        return self.args.len;
    }

    // ╔═══════════════════════════════════════════════╗
    // ║  Locking                                       ║
    // ╚═══════════════════════════════════════════════╝

    /// Lock the shard for a single key. Auto-unlocked on procedure return.
    /// Multiple calls to lockKey are safe — duplicates are skipped.
    pub fn lockKey(self: *Ctx, key: []const u8) void {
        const si = shardIndexFn(key);
        self.acquireShard(si);
    }

    /// Lock shards for two keys in deterministic order (prevents deadlocks).
    /// Auto-unlocked on procedure return.
    pub fn lockKeys2(self: *Ctx, key_a: []const u8, key_b: []const u8) void {
        const a = shardIndexFn(key_a);
        const b = shardIndexFn(key_b);

        if (a == b) {
            self.acquireShard(a);
            return;
        }

        // Always lock low index first to prevent deadlocks
        const low = @min(a, b);
        const high = @max(a, b);
        self.acquireShard(low);
        self.acquireShard(high);
    }

    /// Internal: acquire a shard lock if not already held.
    fn acquireShard(self: *Ctx, si: usize) void {
        // Check if already locked (prevents double-locking)
        for (self.locked_shards[0..self.lock_count]) |held| {
            if (held == si) return;
        }

        if (self.lock_count >= MAX_LOCKS) {
            // Safety: if we hit the limit, this is a programming error.
            // In release builds this silently does nothing (rather than crash the server).
            return;
        }

        self.store.shards[si].mutex.lock();
        self.locked_shards[self.lock_count] = si;
        self.lock_count += 1;
    }

    fn assertNoHeldShardLocks(self: *const Ctx, op: []const u8) void {
        if (std.debug.runtime_safety and self.lock_count != 0) {
            std.debug.panic(
                "Ctx.{s} cannot be called while holding shard locks; call scan/getCopy/countKeys before lockKey/lockKeys2",
                .{op},
            );
        }
    }

    /// Internal: release a specific shard lock. Used by setDurable/setDurableWorm.
    fn releaseShard(self: *Ctx, si: usize) void {
        for (0..self.lock_count) |i| {
            if (self.locked_shards[i] == si) {
                self.store.shards[si].mutex.unlock();
                // Remove from tracking (swap with last)
                self.lock_count -= 1;
                if (i < self.lock_count) {
                    self.locked_shards[i] = self.locked_shards[self.lock_count];
                }
                return;
            }
        }
    }

    /// Release ALL currently-held shard locks and return a snapshot for
    /// later re-acquisition. Used by durable+replicated writes, which need
    /// no shard locks held during the cluster call — `replicateWrite` may
    /// trigger an anti-entropy `iterateAll` that locks every shard, which
    /// deadlocks against any locks held by the calling procedure.
    fn saveAndReleaseAllHeldShards(self: *Ctx) HeldLocks {
        var held: HeldLocks = .{ .indices = undefined, .count = self.lock_count };
        @memcpy(held.indices[0..held.count], self.locked_shards[0..self.lock_count]);

        // Release in reverse order (LIFO) to mirror deinit().
        while (self.lock_count > 0) {
            self.lock_count -= 1;
            self.store.shards[self.locked_shards[self.lock_count]].mutex.unlock();
        }
        return held;
    }

    /// Re-acquire shard locks in ascending index order. Sorting is required
    /// for deadlock safety against concurrent multi-shard lockers, which use
    /// ascending-order acquisition (see `lockKeys2` and the anti-entropy
    /// `iterateAll` loop). Small-n insertion sort — count is ≤ MAX_LOCKS (16).
    fn reacquireAllHeldShards(self: *Ctx, held_in: HeldLocks) void {
        var held = held_in;
        // Skip sort when count <= 1 — `for (1..0)` underflows on count==0,
        // which happens when a procedure uses deleteDurable with no prior
        // lockKey (e.g. vnsdrop's scan-then-delete pattern).
        if (held.count > 1) {
            for (1..held.count) |i| {
                const x = held.indices[i];
                var j = i;
                while (j > 0 and held.indices[j - 1] > x) : (j -= 1) {
                    held.indices[j] = held.indices[j - 1];
                }
                held.indices[j] = x;
            }
        }
        for (held.indices[0..held.count]) |si| {
            self.store.shards[si].mutex.lock();
            self.locked_shards[self.lock_count] = si;
            self.lock_count += 1;
        }
    }

    // ╔═══════════════════════════════════════════════╗
    // ║  Store Access                                  ║
    // ╚═══════════════════════════════════════════════╝

    /// Get the raw value for a key. Caller must hold the key's shard lock.
    /// Falls through to the frozen sst overlay on a live miss (lock-free —
    /// frozen slices are immutable and outlive the store).
    pub fn get(self: *Ctx, key: []const u8) ?[]const u8 {
        const entry = self.store.getUnsafe(key) orelse {
            if (self.store.sstHit(key)) |hit| return hit.value;
            return null;
        };
        return entry.value;
    }

    /// Get an arena-owned copy of a key's value. Locks, copies, and unlocks
    /// internally — safe to call without holding any locks, and the returned
    /// slice remains valid after subsequent scans/writes. Use this when the
    /// value must outlive operations that re-lock shards (e.g. scanPrefix).
    /// Must be called before acquiring any Ctx shard locks.
    pub fn getCopy(self: *Ctx, key: []const u8) !?[]const u8 {
        self.assertNoHeldShardLocks("getCopy");
        return self.store.getValueDupe(key, self.allocator);
    }

    /// Zero-allocation read into a caller-owned buffer. Locks, copies, and unlocks
    /// internally — safe to call without holding any Ctx shard locks.
    pub fn getInto(self: *Ctx, key: []const u8, buf: []u8) Store.GetIntoResult {
        self.assertNoHeldShardLocks("getInto");
        return self.store.getValueInto(key, buf);
    }

    /// Zero-copy read with callback: invokes `cb(user_ctx, value)` on borrowed bytes
    /// under the shard lock (or lock-free for SST hits). Caller must hold no Ctx shard
    /// locks, and `cb` must not retain `value` or call back into Store/NamespaceIndex.
    pub fn readWithCallback(
        self: *Ctx,
        key: []const u8,
        user_ctx: anytype,
        comptime cb: fn (@TypeOf(user_ctx), []const u8) void,
    ) bool {
        self.assertNoHeldShardLocks("readWithCallback");
        return self.store.readWithCallback(key, user_ctx, cb);
    }

    /// Get the value for a key parsed as an integer.
    /// Returns null if key doesn't exist or value is not a valid integer.
    pub fn getInt(self: *Ctx, comptime T: type, key: []const u8) ?T {
        const val = self.get(key) orelse return null;
        return std.fmt.parseInt(T, val, 10) catch null;
    }

    /// Set a key to a string value. Caller must hold the key's shard lock.
    /// WARNING: Uses setUnsafe — bypasses WAL. Data lost on crash before snapshot.
    pub fn set(self: *Ctx, key: []const u8, val: []const u8) void {
        self.store.setUnsafe(key, val, false) catch {};
    }

    /// Set an ephemeral (in-memory, non-WAL) key safely without retaining its shard lock.
    /// Must be called while holding no Ctx shard locks (mirrors `getCopy`).
    pub fn setEphemeral(self: *Ctx, key: []const u8, val: []const u8) void {
        self.assertNoHeldShardLocks("setEphemeral");
        const si = shardIndexFn(key);
        self.store.shards[si].mutex.lock();
        defer self.store.shards[si].mutex.unlock();
        self.store.setUnsafe(key, val, false) catch {};
    }

    /// Delete an ephemeral (in-memory, non-WAL) key safely without retaining its shard lock.
    /// Must be called while holding no Ctx shard locks (mirrors `getCopy`).
    pub fn delEphemeral(self: *Ctx, key: []const u8) void {
        self.assertNoHeldShardLocks("delEphemeral");
        const si = shardIndexFn(key);
        self.store.shards[si].mutex.lock();
        defer self.store.shards[si].mutex.unlock();
        self.store.deleteUnsafe(key);
    }

    /// Set a key durably — goes through the full WAL path and (if a cluster
    /// handle is attached) replicates the write to peers. Matches wire-level
    /// SET semantics: local commit is authoritative; replication failures
    /// are logged but do not fail the write.
    ///
    /// All currently-held shard locks are released for the duration of the
    /// store.set + replicate. This is required because `replicateWrite` can
    /// trigger an anti-entropy scan that locks every shard — holding any
    /// shard lock through the call would deadlock the same thread.
    pub fn setDurable(self: *Ctx, key: []const u8, val: []const u8) !void {
        const held = self.saveAndReleaseAllHeldShards();
        defer self.reacquireAllHeldShards(held);

        try self.store.set(key, val, false);

        if (self.cluster) |c| {
            c.replicateWrite(key, val, false) catch |e| {
                std.log.warn("procedure replication failed: {s}", .{@errorName(e)});
            };
        }
    }

    /// Set a key durably as WORM (immutable once written). Replicated like
    /// `setDurable`; see that method's docs for the lock-dance rationale.
    pub fn setDurableWorm(self: *Ctx, key: []const u8, val: []const u8) !void {
        const held = self.saveAndReleaseAllHeldShards();
        defer self.reacquireAllHeldShards(held);

        try self.store.set(key, val, true);

        if (self.cluster) |c| {
            c.replicateWrite(key, val, true) catch |e| {
                std.log.warn("procedure replication failed: {s}", .{@errorName(e)});
            };
        }
    }

    /// Set a WORM key durably with caller-supplied metadata timestamp.
    /// Used by proof procedures whose canonical bytes already include the
    /// receipt/observation timestamp and need WAL + replication semantics.
    pub fn setDurableWormWithTimestamp(self: *Ctx, key: []const u8, val: []const u8, entry_timestamp: u64) !void {
        const held = self.saveAndReleaseAllHeldShards();
        defer self.reacquireAllHeldShards(held);

        try self.store.setWithTimestamp(key, val, true, entry_timestamp);

        if (self.cluster) |c| {
            c.replicateWrite(key, val, true) catch |e| {
                std.log.warn("procedure replication failed: {s}", .{@errorName(e)});
            };
        }
    }

    /// Delete a key durably — goes through the WAL and replicates to peers.
    /// Returns `error.WormViolation` when the target key is immutable; the
    /// store's WORM check is authoritative. Lock dance mirrors `setDurable`.
    pub fn deleteDurable(self: *Ctx, key: []const u8) !void {
        const held = self.saveAndReleaseAllHeldShards();
        defer self.reacquireAllHeldShards(held);

        try self.store.delete(key);

        if (self.cluster) |c| {
            c.replicateDelete(key) catch |e| {
                std.log.warn("procedure delete replication failed: {s}", .{@errorName(e)});
            };
        }
    }

    /// Wait until every durable write made so far (`setDurable`, `deleteDurable`, ...) is on
    /// stable storage. A procedure whose reply acknowledges those writes calls this last:
    /// with the background WAL writer a durable write returns once its record is queued,
    /// and the fsync follows. Concurrent procedures share one fsync.
    ///
    /// Held shard locks are released for the wait and re-acquired after it. Fails with
    /// `error.WalNeedsRecovery` if the log could not be written.
    pub fn flushDurable(self: *Ctx) !void {
        const held = self.saveAndReleaseAllHeldShards();
        defer self.reacquireAllHeldShards(held);

        try self.store.flushWal();
    }

    /// Set a key to an integer value. Uses internal scratch buffer.
    pub fn setInt(self: *Ctx, key: []const u8, val: anytype) void {
        const str = std.fmt.bufPrint(&self.int_buf, "{d}", .{val}) catch return;
        self.set(key, str);
    }

    /// Check if a key exists. Caller must hold the key's shard lock.
    pub fn exists(self: *Ctx, key: []const u8) bool {
        return self.store.getUnsafe(key) != null;
    }

    /// Delete a key. Caller must hold the key's shard lock.
    /// Note: this is the unsafe internal delete (no WORM check, no WAL).
    /// For procedures this is appropriate since the lock is already held.
    /// Routed through the store so the ordered key index stays in sync.
    pub fn del(self: *Ctx, key: []const u8) void {
        self.store.deleteUnsafe(key);
    }

    /// Get entry metadata (timestamp). Frozen sst entries report their
    /// segment's build timestamp.
    pub fn getTimestamp(self: *Ctx, key: []const u8) ?u64 {
        const entry = self.store.getUnsafe(key) orelse {
            if (self.store.sstHit(key)) |hit| return hit.timestamp;
            return null;
        };
        return entry.timestamp;
    }

    // ╔═══════════════════════════════════════════════╗
    // ║  Responses                                     ║
    // ╚═══════════════════════════════════════════════╝

    /// Return success with no payload.
    pub fn ok(_: *const Ctx) Result {
        return .ok;
    }

    /// Return an error message. The string must be a comptime literal or
    /// have a lifetime that outlives the response (arena-allocated).
    pub fn err(self: *Ctx, msg: []const u8) Result {
        // Duplicate into the arena allocator so the response outlives the procedure.
        return .{ .err = self.allocator.dupe(u8, msg) catch "internal_error" };
    }

    /// Return a string value (copies into `self.allocator`).
    pub fn value(self: *Ctx, data: []const u8) Result {
        return .{ .value = self.allocator.dupe(u8, data) catch null };
    }

    /// Transfer ownership of a slice already allocated with `self.allocator`
    /// (e.g. from `ArrayListUnmanaged.toOwnedSlice(ctx.allocator)`) without
    /// allocating and copying it a second time.
    pub fn valueOwned(_: *const Ctx, owned: []u8) Result {
        return .{ .value = owned };
    }

    /// Return an integer value as a string.
    pub fn valueInt(self: *Ctx, val: anytype) Result {
        const str = std.fmt.bufPrint(&self.int_buf, "{d}", .{val}) catch return .{ .err = "format_error" };
        return self.value(str);
    }

    // ╔═══════════════════════════════════════════════╗
    // ║  Utilities                                     ║
    // ╚═══════════════════════════════════════════════╝

    /// Format a string using the internal scratch buffer.
    /// The returned slice is valid until the next fmt() call.
    pub fn fmt(self: *Ctx, comptime format: []const u8, fmtArgs: anytype) []const u8 {
        return std.fmt.bufPrint(&self.fmt_buf, format, fmtArgs) catch &.{};
    }

    /// Current server timestamp in milliseconds since epoch.
    pub fn timestamp(_: *const Ctx) u64 {
        return @intCast(compat.nowMs());
    }

    /// Compare two byte slices for equality.
    pub fn eql(_: *const Ctx, a: []const u8, b: []const u8) bool {
        return std.mem.eql(u8, a, b);
    }

    /// Get the authenticated identity (SCT subject) for this connection.
    /// Returns null if the connection is not authenticated.
    pub fn identity(self: *const Ctx) ?[]const u8 {
        return self._identity;
    }

    /// Get the verified SCT TokenState for this connection, if authenticated.
    pub fn tokenState(self: *const Ctx) ?*const auth.TokenState {
        return self.auth_context.tokenState();
    }

    /// Mint a signed Ed25519 SCT using the configured `auth_mint` signing key.
    /// Returned `token` is allocated from `self.allocator` (request arena).
    pub fn mintSct(
        self: *const Ctx,
        subject: []const u8,
        ttl_s: u64,
        caps: []const auth.Capability,
    ) !struct { token: []u8, exp: u64, jti: u32 } {
        const mint = self.auth_mint orelse return error.AuthMintNotConfigured;
        const effective_ttl: u64 = if (ttl_s == 0) mint.default_ttl_s else ttl_s;
        if (effective_ttl == 0) return error.InvalidTtl;
        if (mint.max_ttl_s > 0 and effective_ttl > mint.max_ttl_s) return error.TtlExceedsMax;

        var jti_bytes: [4]u8 = undefined;
        compat.randomBytes(&jti_bytes);
        const jti = std.mem.readInt(u32, &jti_bytes, .big);
        const now_s: u64 = @intCast(@divFloor(self.timestamp(), 1000));
        const exp = now_s + effective_ttl;

        const token = try auth.encode(subject, now_s, exp, jti, caps, mint.secret_key, self.allocator);
        return .{ .token = token, .exp = exp, .jti = jti };
    }

    pub fn permits(self: *const Ctx, op: auth.Operation, target: []const u8) bool {
        return switch (self.auth_context) {
            .trusted, .disabled, .optional => true,
            .enforce => |maybe_state| blk: {
                const state = maybe_state orelse break :blk false;
                break :blk state.permits(op, target);
            },
        };
    }

    /// Whether the caller may perform `op` on every key under `prefix`. See
    /// `TokenState.permitsPrefix` — exact capabilities never cover a range.
    pub fn permitsPrefix(self: *const Ctx, op: auth.Operation, prefix: []const u8) bool {
        return switch (self.auth_context) {
            .trusted, .disabled, .optional => true,
            .enforce => |maybe_state| blk: {
                const state = maybe_state orelse break :blk false;
                break :blk state.permitsPrefix(op, prefix);
            },
        };
    }

    /// Like `permits`, but a wildcard capability does not count (see
    /// `TokenState.permitsExplicit`). `.trusted`/`.disabled`/`.optional` still pass.
    pub fn permitsExplicit(self: *const Ctx, op: auth.Operation, target: []const u8) bool {
        return switch (self.auth_context) {
            .trusted, .disabled, .optional => true,
            .enforce => |maybe_state| blk: {
                const state = maybe_state orelse break :blk false;
                break :blk state.permitsExplicit(op, target);
            },
        };
    }

    fn operationFor(access: NamespaceAccess) auth.Operation {
        return switch (access) {
            .read => .get,
            .write => .set,
            .delete => .delete,
        };
    }

    // ╔═══════════════════════════════════════════════╗
    // ║  Key-scope authorization                       ║
    // ╚═══════════════════════════════════════════════╝
    //
    // `EXEC` is gated on the procedure NAME only. A procedure that reads or
    // writes keys named by its arguments must check those keys itself, or a
    // token holding `exec <proc>` reaches the whole keyspace. Rule of thumb:
    // require the capabilities a client would need to do the same work with
    // raw GET/SET/DEL — `requireKey` for a single key, `requirePrefix` for a
    // range (scan, count, drop, rebuild). Derived bookkeeping keys the
    // procedure writes on its own behalf (counters, `meta:` records, BQ
    // companions) are not re-checked. The executor maps
    // `error.PermissionDenied` to the same "permission denied" response the
    // wire-level gate produces, so `try ctx.requireRead(key)` is enough.

    /// Require `access` on one key. `.trusted`/`.disabled` callers always pass.
    pub fn requireKey(self: *const Ctx, key: []const u8, access: NamespaceAccess) error{PermissionDenied}!void {
        if (!self.permits(operationFor(access), key)) return error.PermissionDenied;
    }

    pub fn requireRead(self: *const Ctx, key: []const u8) error{PermissionDenied}!void {
        return self.requireKey(key, .read);
    }

    pub fn requireWrite(self: *const Ctx, key: []const u8) error{PermissionDenied}!void {
        return self.requireKey(key, .write);
    }

    pub fn requireDelete(self: *const Ctx, key: []const u8) error{PermissionDenied}!void {
        return self.requireKey(key, .delete);
    }

    /// Require `access` on every key under `prefix` (scans, counts, drops,
    /// rebuilds). Only a prefix/wildcard capability covering `prefix` passes.
    pub fn requirePrefix(self: *const Ctx, prefix: []const u8, access: NamespaceAccess) error{PermissionDenied}!void {
        if (!self.permitsPrefix(operationFor(access), prefix)) return error.PermissionDenied;
    }

    /// Procedure-only authority over a pseudo-target such as `chat:<room>` or
    /// `auth:mint:<ns>`: admin (`all`) authority, or an explicit `exec` capability
    /// covering `target` — exact, or a prefix that spells out at least the target's
    /// family including its ':' (`"chat:"`, `"auth:mint:"`); never a wildcard, an
    /// empty prefix or a prefix that stops short of the family. Use this when a
    /// procedure builds its keys itself and binds the caller's identity into
    /// what it writes: granting the raw `set` on those keys instead would let a
    /// client bypass the procedure and forge records under another name.
    /// Pseudo-targets contain ':' so they never collide with procedure names.
    pub fn requireExecTarget(self: *const Ctx, target: []const u8) error{PermissionDenied}!void {
        if (self.permits(.all, "")) return;
        if (!self.permitsExplicit(.exec, target)) return error.PermissionDenied;
    }

    pub fn requireNamespace(self: *Ctx, ns: []const u8, access: NamespaceAccess) !void {
        const mem_prefix = try std.fmt.allocPrint(self.allocator, "mem:{s}:", .{ns});
        defer self.allocator.free(mem_prefix);
        const vec_prefix = try std.fmt.allocPrint(self.allocator, "vec:mem:{s}:", .{ns});
        defer self.allocator.free(vec_prefix);
        const bq_prefix = try std.fmt.allocPrint(self.allocator, "bq:vec:mem:{s}:", .{ns});
        defer self.allocator.free(bq_prefix);
        const config_prefix = try std.fmt.allocPrint(self.allocator, "__meta:mem:{s}:", .{ns});
        defer self.allocator.free(config_prefix);

        // Namespace access is a RANGE grant — every key under the four
        // prefixes — so an exact capability that merely equals a prefix
        // string must not pass (see `permitsPrefix`).
        const op = operationFor(access);
        if (!self.permitsPrefix(op, mem_prefix)) return error.PermissionDenied;
        if (!self.permitsPrefix(op, vec_prefix)) return error.PermissionDenied;
        if (!self.permitsPrefix(op, bq_prefix)) return error.PermissionDenied;
        if (!self.permitsPrefix(op, config_prefix)) return error.PermissionDenied;
    }

    pub fn authMintConfig(self: *const Ctx) ?AuthMintConfig {
        return self.auth_mint;
    }

    /// Publish an event to all subscribers of `channel`. No-op if the event
    /// bus is unattached (tests, single-node builds). Errors are logged and
    /// swallowed — pub/sub is best-effort from the procedure's perspective.
    ///
    /// Releases all held shard locks for the duration of the fanout (same
    /// dance as `setDurable`). Event delivery may do socket I/O; holding a
    /// store shard across that would wedge STATUS/GET on that shard (#84).
    pub fn publish(self: *Ctx, channel: []const u8, message: []const u8) void {
        const bus = self.event_bus orelse return;
        const held = self.saveAndReleaseAllHeldShards();
        defer self.reacquireAllHeldShards(held);
        bus.publish(channel, message) catch |e| {
            std.log.warn("procedure publish to '{s}' failed: {s}", .{ channel, @errorName(e) });
        };
    }

    /// Generate random hex string. Returns a slice from the fmt scratch buffer.
    pub fn randomHex(self: *Ctx, byte_count: usize) []const u8 {
        const max = @min(byte_count, self.fmt_buf.len / 2);
        var rand_bytes: [256]u8 = undefined;
        const actual = @min(max, rand_bytes.len);
        compat.randomBytes(rand_bytes[0..actual]);

        var i: usize = 0;
        for (rand_bytes[0..actual]) |b| {
            const hex = "0123456789abcdef";
            self.fmt_buf[i] = hex[b >> 4];
            self.fmt_buf[i + 1] = hex[b & 0x0f];
            i += 2;
        }
        return self.fmt_buf[0..i];
    }

    // ╔═══════════════════════════════════════════════╗
    // ║  Key Scanning                                  ║
    // ╚═══════════════════════════════════════════════╝

    /// Scan for keys matching a prefix. Returns arena-allocated copies sorted by key (ascending).
    /// Locks each shard independently — caller MUST NOT hold any Ctx shard locks.
    /// O(log n) seek per shard via the ordered key index + O(matches) copying;
    /// `limit` keeps the LAST N in ascending order and bounds the copies.
    pub fn scan(self: *Ctx, prefix: []const u8, limit: usize) ![]Store.ScanResult {
        self.assertNoHeldShardLocks("scan");
        return self.store.scanPrefix(prefix, limit, self.allocator);
    }

    /// Like `scan`, but the limit keeps the FIRST N matches in ascending order
    /// — the natural cut for autocomplete and forward pagination. Caller MUST
    /// NOT hold any Ctx shard locks.
    pub fn scanFirst(self: *Ctx, prefix: []const u8, limit: usize) ![]Store.ScanResult {
        self.assertNoHeldShardLocks("scanFirst");
        return self.store.scanPrefixFirst(prefix, limit, self.allocator);
    }

    /// Cursor-paginated prefix scan: returns entries matching `prefix` with key
    /// strictly greater than `after`. Caller MUST NOT hold any Ctx shard locks.
    pub fn scanAfter(self: *Ctx, prefix: []const u8, after: ?[]const u8, limit: usize, keep_first: bool) ![]Store.ScanResult {
        self.assertNoHeldShardLocks("scanAfter");
        return self.store.scanPrefixAfter(prefix, after, limit, self.allocator, if (keep_first) .first else .last);
    }

    /// Keys-only prefix scan: skips copying entry values (returns `.value = &.{}`).
    /// Caller MUST NOT hold any Ctx shard locks.
    pub fn scanKeysAfter(self: *Ctx, prefix: []const u8, after: ?[]const u8, limit: usize, keep_first: bool) ![]Store.ScanResult {
        self.assertNoHeldShardLocks("scanKeysAfter");
        return self.store.scanPrefixKeysAfter(prefix, after, limit, self.allocator, if (keep_first) .first else .last);
    }

    /// Callback-based prefix scan — yields borrowed key/value slices (no
    /// arena copy). See Store.scanPrefixCallback for the callback contract.
    ///
    /// The caller MUST NOT hold any shard locks when calling this — the scan
    /// will deadlock against its own held lock (same contract as `scan`).
    pub fn scanCallback(
        self: *Ctx,
        prefix: []const u8,
        context: *anyopaque,
        callback: *const fn (
            context: *anyopaque,
            key: []const u8,
            value: []const u8,
            timestamp: u64,
            is_worm: bool,
        ) Store.ScanAction,
    ) error{OutOfMemory}!void {
        self.assertNoHeldShardLocks("scanCallback");
        try self.store.scanPrefixCallback(prefix, context, callback);
    }

    /// Count keys matching a prefix. Lightweight — no allocation. Caller MUST
    /// NOT hold any Ctx shard locks.
    pub fn countKeys(self: *Ctx, prefix: []const u8) usize {
        self.assertNoHeldShardLocks("countKeys");
        return self.store.countPrefix(prefix);
    }
};

test "Ctx arg helpers" {
    const testing = std.testing;
    var store: Store = undefined; // not accessed in arg tests
    const args = &[_][]const u8{ "hello", "42", "bad" };
    var ctx = Ctx.init(&store, args, testing.allocator, null, null, null, null);
    defer ctx.deinit();

    try testing.expectEqualStrings("hello", ctx.arg(0).?);
    try testing.expectEqualStrings("42", ctx.arg(1).?);
    try testing.expect(ctx.arg(5) == null);
    try testing.expectEqual(@as(i64, 42), ctx.argInt(i64, 1).?);
    try testing.expect(ctx.argInt(i64, 2) == null); // "bad" is not a number
    try testing.expect(ctx.argInt(i64, 99) == null); // out of bounds
    try testing.expectEqual(@as(usize, 3), ctx.argCount());
    try testing.expect(ctx.identity() == null); // no identity
}

test "Ctx.publish releases shard locks during fanout" {
    const testing = std.testing;
    const Config = @import("../core/config.zig").Config;

    var store = try Store.init(testing.allocator, Config{ .persistence = .none });
    defer store.deinit();

    var bus = EventBus.init(testing.allocator);
    defer bus.deinit();

    const Probe = struct {
        store: *Store,
        saw_unlocked_shard: bool = false,

        fn write(raw: *anyopaque, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            // If publish released locks, tryLock on every shard should succeed.
            var all_free = true;
            for (&self.store.shards) |*shard| {
                if (!shard.mutex.tryLock()) {
                    all_free = false;
                    break;
                }
                shard.mutex.unlock();
            }
            self.saw_unlocked_shard = all_free;
        }
    };

    var probe = Probe{ .store = &store };
    _ = try bus.subscribe("ch", Probe.write, @ptrCast(&probe));

    var ctx = Ctx.init(&store, &.{}, testing.allocator, null, null, &bus, null);
    defer ctx.deinit();

    ctx.lockKey("some-key");
    try testing.expect(ctx.lock_count >= 1);
    ctx.publish("ch", "hello");
    // Locks re-acquired after fanout.
    try testing.expect(ctx.lock_count >= 1);
    try testing.expect(probe.saw_unlocked_shard);
}

test "Ctx.requireKey/requirePrefix honor the enforce context; trusted bypasses" {
    const testing = std.testing;
    var store: Store = undefined; // never touched by the checks
    const caps = [_]auth.Capability{
        .{ .op = .get, .match_type = .prefix, .pattern = "user:alice:" },
        .{ .op = .set, .match_type = .exact, .pattern = "user:alice:profile" },
    };
    const state = auth.TokenState{ .subject = "alice", .iat = 0, .exp = 0, .jti = 0, .capabilities = &caps };

    var scoped = Ctx.initWithAuth(&store, &.{}, testing.allocator, .{ .enforce = &state }, null, null, null, null);
    defer scoped.deinit();
    try scoped.requireRead("user:alice:profile");
    try scoped.requireWrite("user:alice:profile");
    try testing.expectError(error.PermissionDenied, scoped.requireRead("user:bob:profile"));
    try testing.expectError(error.PermissionDenied, scoped.requireWrite("user:alice:other"));
    try testing.expectError(error.PermissionDenied, scoped.requireDelete("user:alice:profile"));
    try scoped.requirePrefix("user:alice:", .read);
    try scoped.requirePrefix("user:alice:posts:", .read);
    try testing.expectError(error.PermissionDenied, scoped.requirePrefix("user:", .read));
    // The exact set cap does not authorize a range write even on its own key as prefix.
    try testing.expectError(error.PermissionDenied, scoped.requirePrefix("user:alice:profile", .write));

    var anon = Ctx.initWithAuth(&store, &.{}, testing.allocator, .{ .enforce = null }, null, null, null, null);
    defer anon.deinit();
    try testing.expectError(error.PermissionDenied, anon.requireRead("anything"));
    try testing.expectError(error.PermissionDenied, anon.requireExecTarget("chat:lobby"));

    // Pseudo-target authority: explicit exec grants pass, exec wildcard and raw set do not.
    const room_caps = [_]auth.Capability{
        .{ .op = .exec, .match_type = .prefix, .pattern = "chat:lob" },
        .{ .op = .set, .match_type = .prefix, .pattern = "chat:" },
    };
    const room_state = auth.TokenState{ .subject = "r", .iat = 0, .exp = 0, .jti = 0, .capabilities = &room_caps };
    var room = Ctx.initWithAuth(&store, &.{}, testing.allocator, .{ .enforce = &room_state }, null, null, null, null);
    defer room.deinit();
    try room.requireExecTarget("chat:lobby");
    try testing.expectError(error.PermissionDenied, room.requireExecTarget("chat:ops"));
    const wild_caps = [_]auth.Capability{.{ .op = .exec, .match_type = .wildcard, .pattern = "" }};
    const wild_state = auth.TokenState{ .subject = "w", .iat = 0, .exp = 0, .jti = 0, .capabilities = &wild_caps };
    var wild = Ctx.initWithAuth(&store, &.{}, testing.allocator, .{ .enforce = &wild_state }, null, null, null, null);
    defer wild.deinit();
    try testing.expectError(error.PermissionDenied, wild.requireExecTarget("chat:lobby"));
    // An empty or family-short exec prefix is the same thing in disguise.
    const short_caps = [_]auth.Capability{
        .{ .op = .exec, .match_type = .prefix, .pattern = "" },
        .{ .op = .exec, .match_type = .prefix, .pattern = "ch" },
    };
    const short_state = auth.TokenState{ .subject = "s", .iat = 0, .exp = 0, .jti = 0, .capabilities = &short_caps };
    var short = Ctx.initWithAuth(&store, &.{}, testing.allocator, .{ .enforce = &short_state }, null, null, null, null);
    defer short.deinit();
    try testing.expectError(error.PermissionDenied, short.requireExecTarget("chat:lobby"));

    var trusted = Ctx.init(&store, &.{}, testing.allocator, null, null, null, null);
    defer trusted.deinit();
    try trusted.requireDelete("anything");
    try trusted.requirePrefix("", .delete);
}

test "Ctx.getInto, readWithCallback, and valueOwned avoid redundant copies and leak zero memory" {
    const testing = std.testing;
    const Config = @import("../core/config.zig").Config;

    var store = try Store.init(testing.allocator, Config{ .persistence = .none });
    defer store.deinit();
    try store.set("k:1", "payload-1234", false);

    var ctx = Ctx.init(&store, &.{}, testing.allocator, null, null, null, null);
    defer ctx.deinit();

    var small_buf: [4]u8 = undefined;
    switch (ctx.getInto("k:1", &small_buf)) {
        .too_small => |n| try testing.expectEqual(@as(usize, 12), n),
        else => return error.TestUnexpectedResult,
    }

    var ok_buf: [32]u8 = undefined;
    switch (ctx.getInto("k:1", &ok_buf)) {
        .hit => |slice| try testing.expectEqualStrings("payload-1234", slice),
        else => return error.TestUnexpectedResult,
    }

    switch (ctx.getInto("k:missing", &ok_buf)) {
        .miss => {},
        else => return error.TestUnexpectedResult,
    }

    const Probe = struct {
        matched: bool = false,
        fn cb(self: *@This(), val: []const u8) void {
            self.matched = std.mem.eql(u8, val, "payload-1234");
        }
    };
    var probe = Probe{};
    try testing.expect(ctx.readWithCallback("k:1", &probe, Probe.cb));
    try testing.expect(probe.matched);
    try testing.expect(!ctx.readWithCallback("k:missing", &probe, Probe.cb));

    var list: std.ArrayListUnmanaged(u8) = .empty;
    try list.appendSlice(testing.allocator, "{\"ok\":true}");
    const owned = try list.toOwnedSlice(testing.allocator);
    const res = ctx.valueOwned(owned);
    defer testing.allocator.free(res.value.?);
    try testing.expectEqual(@intFromPtr(owned.ptr), @intFromPtr(res.value.?.ptr));
    try testing.expectEqualStrings("{\"ok\":true}", res.value.?);
}

test "Ctx optional auth exposes identity and mintSct produces verifiable Ed25519 SCT" {
    const testing = std.testing;
    var store: Store = undefined;
    const kp = auth.generateKeypair();
    const mint = AuthMintConfig{
        .secret_key = &kp.secret_key,
        .default_ttl_s = 300,
        .max_ttl_s = 3600,
    };

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Unauthenticated optional context: identity is null, mintSct still works with server key.
    var anon = Ctx.initWithAuth(&store, &.{}, arena, .{ .optional = null }, mint, null, null, null);
    defer anon.deinit();
    try testing.expect(anon.identity() == null);
    try testing.expect(anon.tokenState() == null);

    const caps = [_]auth.Capability{
        .{ .op = .exec, .match_type = .prefix, .pattern = "aw_" },
    };
    const minted = try anon.mintSct("acc_42", 600, &caps);
    const parsed = try auth.verifyAndParse(minted.token, &[_]auth.PublicKey{kp.public_key}, arena, 3600);
    try testing.expectEqualStrings("acc_42", parsed.subject);
    try testing.expect(parsed.permits(.exec, "aw_account_me"));

    // Authenticated optional context: identity and tokenState are populated.
    var authed = Ctx.initWithAuth(&store, &.{}, arena, .{ .optional = &parsed }, mint, null, null, null);
    defer authed.deinit();
    try testing.expectEqualStrings("acc_42", authed.identity().?);
    try testing.expect(authed.tokenState() != null);
}
