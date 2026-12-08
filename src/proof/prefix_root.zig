//! Deterministic prefix roots for compact anti-entropy checks.
//!
//! The root is over sorted `(key, value, is_worm, timestamp)` leaves for a
//! store prefix. It is diagnostic/repair metadata, not a replacement for
//! append-log checkpoint signatures.

const std = @import("std");
const Store = @import("../storage/store.zig").Store;
const Config = @import("../core/config.zig").Config;

pub const ROOT_ALG = "prefix-sha256-v1";
pub const HASH_LEN = 32;
pub const Hash = [HASH_LEN]u8;

pub const Summary = struct {
    entry_count: usize,
    root: Hash,
};

pub fn compute(
    allocator: std.mem.Allocator,
    store: *Store,
    prefix: []const u8,
    first_limit: usize,
) !Summary {
    return computeInternal(allocator, store, prefix, if (first_limit == 0) null else first_limit);
}

pub fn computeFirstN(
    allocator: std.mem.Allocator,
    store: *Store,
    prefix: []const u8,
    first_count: usize,
) !Summary {
    return computeInternal(allocator, store, prefix, first_count);
}

fn computeInternal(
    allocator: std.mem.Allocator,
    store: *Store,
    prefix: []const u8,
    first_limit: ?usize,
) !Summary {
    if (first_limit != null and first_limit.? == 0) {
        return .{
            .entry_count = 0,
            .root = emptyRoot(prefix),
        };
    }

    // Zero-copy streaming fast path when no frozen SST overlay is mounted:
    // `store.scanPrefixCallback` walks `OrderedIndex` in strict global ascending
    // order without copying keys/values or allocating a leaf buffer. An O(log N)
    // `[64]Hash` binary carry stack folds the exact same Merkle tree as `merkleRoot`.
    if (store.sst_count == 0) {
        const StreamState = struct {
            acc: MerkleAccumulator = .{},
            limit: ?usize,

            fn onEntry(
                raw: *anyopaque,
                key: []const u8,
                value: []const u8,
                timestamp: u64,
                is_worm: bool,
            ) Store.ScanAction {
                const self: *@This() = @ptrCast(@alignCast(raw));
                self.acc.push(leafHashFields(key, value, timestamp, is_worm));
                if (self.limit) |lim| {
                    if (self.acc.count >= lim) return .stop;
                }
                return .cont;
            }
        };

        var state = StreamState{ .limit = first_limit };
        try store.scanPrefixCallback(prefix, @ptrCast(&state), StreamState.onEntry);
        return .{
            .entry_count = state.acc.count,
            .root = state.acc.finalize(prefix),
        };
    }

    const results = try store.scanPrefixFirst(prefix, first_limit orelse 0, allocator);
    defer freeScanResults(allocator, results);

    var acc = MerkleAccumulator{};
    for (results) |r| {
        acc.push(leafHash(r));
    }

    return .{
        .entry_count = acc.count,
        .root = acc.finalize(prefix),
    };
}

/// Streaming O(log N)-memory binary Merkle accumulator producing bit-exact
/// parity with bottom-up odd-node promotion in `merkleRoot`.
const MerkleAccumulator = struct {
    slots: [64]Hash = undefined,
    mask: u64 = 0,
    count: usize = 0,

    fn push(self: *MerkleAccumulator, leaf: Hash) void {
        var cur = leaf;
        var h: u6 = 0;
        while ((self.mask & (@as(u64, 1) << h)) != 0) {
            cur = nodeHash(self.slots[h], cur);
            self.mask &= ~(@as(u64, 1) << h);
            h += 1;
        }
        self.slots[h] = cur;
        self.mask |= (@as(u64, 1) << h);
        self.count += 1;
    }

    fn finalize(self: *const MerkleAccumulator, prefix: []const u8) Hash {
        if (self.mask == 0) return emptyRoot(prefix);
        var m = self.mask;
        const first_bit: u6 = @intCast(@ctz(m));
        var acc = self.slots[first_bit];
        m &= m - 1;
        while (m != 0) {
            const bit: u6 = @intCast(@ctz(m));
            acc = nodeHash(self.slots[bit], acc);
            m &= m - 1;
        }
        return acc;
    }
};

fn emptyRoot(prefix: []const u8) Hash {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("wormdb.prefix-root.empty.v1");
    updateLenBytes(&h, prefix);
    var out: Hash = undefined;
    h.final(&out);
    return out;
}

fn leafHash(entry: Store.ScanResult) Hash {
    return leafHashFields(entry.key, entry.value, entry.timestamp, entry.is_worm);
}

fn leafHashFields(key: []const u8, value: []const u8, timestamp: u64, is_worm: bool) Hash {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("wormdb.prefix-root.leaf.v1");
    updateLenBytes(&h, key);
    updateLenBytes(&h, value);
    h.update(&[_]u8{if (is_worm) 1 else 0});
    var ts_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &ts_buf, timestamp, .big);
    h.update(&ts_buf);
    var out: Hash = undefined;
    h.final(&out);
    return out;
}

fn merkleRoot(allocator: std.mem.Allocator, prefix: []const u8, leaves: []const Hash) !Hash {
    if (leaves.len == 0) return emptyRoot(prefix);

    var level = try allocator.dupe(Hash, leaves);
    defer allocator.free(level);
    var len = level.len;
    while (len > 1) {
        var out_i: usize = 0;
        var in_i: usize = 0;
        while (in_i < len) {
            if (in_i + 1 == len) {
                level[out_i] = level[in_i];
                in_i += 1;
            } else {
                level[out_i] = nodeHash(level[in_i], level[in_i + 1]);
                in_i += 2;
            }
            out_i += 1;
        }
        len = out_i;
    }
    return level[0];
}

fn nodeHash(left: Hash, right: Hash) Hash {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("wormdb.prefix-root.node.v1");
    h.update(&left);
    h.update(&right);
    var out: Hash = undefined;
    h.final(&out);
    return out;
}

fn updateLenBytes(h: *std.crypto.hash.sha2.Sha256, bytes: []const u8) void {
    var len_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_buf, bytes.len, .big);
    h.update(&len_buf);
    h.update(bytes);
}

fn freeScanResults(allocator: std.mem.Allocator, results: []Store.ScanResult) void {
    for (results) |r| {
        allocator.free(r.key);
        allocator.free(r.value);
    }
    allocator.free(results);
}

test "prefix root is deterministic across insert order" {
    const testing = std.testing;

    var a = try Store.init(testing.allocator, Config{ .persistence = .none });
    defer a.deinit();
    var b = try Store.init(testing.allocator, Config{ .persistence = .none });
    defer b.deinit();

    try a.setWithTimestamp("p:b", "two", true, 20);
    try a.setWithTimestamp("p:a", "one", true, 10);
    try b.setWithTimestamp("p:a", "one", true, 10);
    try b.setWithTimestamp("p:b", "two", true, 20);

    const root_a = try compute(testing.allocator, &a, "p:", 0);
    const root_b = try compute(testing.allocator, &b, "p:", 0);
    try testing.expectEqual(@as(usize, 2), root_a.entry_count);
    try testing.expectEqualSlices(u8, root_a.root[0..], root_b.root[0..]);
}

test "prefix root changes with timestamp or worm flag" {
    const testing = std.testing;

    var a = try Store.init(testing.allocator, Config{ .persistence = .none });
    defer a.deinit();
    var b = try Store.init(testing.allocator, Config{ .persistence = .none });
    defer b.deinit();

    try a.setWithTimestamp("p:a", "one", true, 10);
    try b.setWithTimestamp("p:a", "one", false, 11);

    const root_a = try compute(testing.allocator, &a, "p:", 0);
    const root_b = try compute(testing.allocator, &b, "p:", 0);
    try testing.expect(!std.mem.eql(u8, root_a.root[0..], root_b.root[0..]));
}

test "streaming MerkleAccumulator matches reference merkleRoot for all sizes 0..257" {
    const testing = std.testing;
    var leaves: [257]Hash = undefined;
    for (0..leaves.len) |i| {
        var kb: [32]u8 = undefined;
        const k = std.fmt.bufPrint(&kb, "p:{d:0>4}", .{i}) catch unreachable;
        leaves[i] = leafHashFields(k, "val", @intCast(i + 1), (i & 1) == 0);
    }

    for (0..leaves.len + 1) |n| {
        const expected = try merkleRoot(testing.allocator, "p:", leaves[0..n]);
        var acc = MerkleAccumulator{};
        for (leaves[0..n]) |lf| acc.push(lf);
        const actual = acc.finalize("p:");
        try testing.expectEqual(n, acc.count);
        try testing.expectEqualSlices(u8, &expected, &actual);
    }
}

test "streaming compute honors first_limit and matches reference merkleRoot" {
    const testing = std.testing;
    var st = try Store.init(testing.allocator, Config{ .persistence = .none });
    defer st.deinit();

    var kb: [32]u8 = undefined;
    for (0..137) |i| {
        const k = std.fmt.bufPrint(&kb, "ns:{d:0>5}", .{136 - i}) catch unreachable;
        try st.setWithTimestamp(k, "payload", (i & 1) == 0, @intCast(1000 + i));
    }

    for ([_]usize{ 0, 1, 2, 3, 7, 64, 65, 137, 200 }) |lim| {
        const summary = try computeFirstN(testing.allocator, &st, "ns:", lim);
        const expected_count = @min(lim, 137);
        try testing.expectEqual(expected_count, summary.entry_count);

        const scanned = try st.scanPrefixFirst("ns:", if (lim == 0) 0 else lim, testing.allocator);
        defer freeScanResults(testing.allocator, scanned);
        const slice = if (lim == 0) scanned[0..0] else scanned;
        var leaves = try testing.allocator.alloc(Hash, slice.len);
        defer testing.allocator.free(leaves);
        for (slice, 0..) |r, idx| leaves[idx] = leafHash(r);
        const ref_root = try merkleRoot(testing.allocator, "ns:", leaves);
        try testing.expectEqualSlices(u8, &ref_root, &summary.root);
    }
}
