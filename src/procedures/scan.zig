//! Built-in SCAN procedure
//!
//! Scans keys by prefix, returning matching entries as JSON.
//! EXEC scan <prefix> [limit] [cut] [after=<cursor>] [keys_only|hex]
//!
//! - prefix: key prefix to match (e.g., "chat:general:", "user:")
//! - limit: max results (default: 100, max: 1000)
//! - cut: which end of the ascending match set the limit keeps —
//!   "last" (default; newest-last for timestamp-keyed data) or
//!   "first" (autocomplete / forward pagination)
//! - after=<cursor>: optional exclusive lower-bound key cursor for forward pagination
//! - keys_only: optional flag — omit values (`[{"k":"key","ts":1709...}, ...]`)
//!   with zero value copying or JSON escaping (ideal for binary-valued indexes)
//! - hex: optional flag — encode each value as lowercase hexadecimal
//!   (`[{"k":"key","v":"deadbeef","ts":1709...}, ...]`) so arbitrary binary
//!   payloads produce 100% valid JSON
//! - Default returns JSON array: [{"k":"key","v":"value","ts":1709...}, ...]
//! - Results sorted by key ascending (lexicographic order)

const std = @import("std");
const Ctx = @import("context.zig").Ctx;

const DEFAULT_LIMIT: usize = 100;
const MAX_LIMIT: usize = 1000;

const ValueMode = enum { json_string, hex, keys_only };

pub fn execute(ctx: *Ctx) anyerror!Ctx.Result {
    const prefix = ctx.arg(0) orelse return ctx.err("scan requires at least 1 arg: <prefix> [limit] [cut] [after=<cursor>] [keys_only|hex]");
    // Range read: the token must cover every key under the prefix.
    try ctx.requirePrefix(prefix, .read);

    // Parse optional positional limit + cut + after=<cursor> + value mode flags.
    var limit: usize = DEFAULT_LIMIT;
    var keep_first = false;
    var cut_explicit = false;
    var after_cursor: ?[]const u8 = null;
    var value_mode: ValueMode = .json_string;

    var arg_idx: usize = 1;
    if (ctx.arg(1)) |arg1| {
        if (std.fmt.parseInt(usize, arg1, 10)) |l| {
            limit = @min(l, MAX_LIMIT);
            if (limit == 0) limit = DEFAULT_LIMIT;
            arg_idx = 2;
        } else |_| {}
    }

    while (ctx.arg(arg_idx)) |tok| : (arg_idx += 1) {
        if (std.mem.startsWith(u8, tok, "after=")) {
            after_cursor = tok["after=".len..];
            if (!cut_explicit) keep_first = true;
        } else if (std.mem.eql(u8, tok, "first")) {
            keep_first = true;
            cut_explicit = true;
        } else if (std.mem.eql(u8, tok, "last")) {
            keep_first = false;
            cut_explicit = true;
        } else if (std.mem.eql(u8, tok, "keys_only")) {
            value_mode = .keys_only;
        } else if (std.mem.eql(u8, tok, "hex")) {
            value_mode = .hex;
        } else {
            return ctx.err("scan option must be 'first', 'last', 'after=<cursor>', 'keys_only', or 'hex'");
        }
    }

    // Execute prefix scan (arena-allocated, safe after shard unlock)
    const results = if (value_mode == .keys_only)
        try ctx.scanKeysAfter(prefix, after_cursor, limit, keep_first)
    else if (after_cursor != null)
        try ctx.scanAfter(prefix, after_cursor, limit, keep_first)
    else if (keep_first)
        try ctx.scanFirst(prefix, limit)
    else
        try ctx.scan(prefix, limit);

    // Build JSON response with pre-estimated capacity to avoid repeated growth reallocs.
    var est_bytes: usize = 2;
    for (results) |r| {
        const val_est: usize = switch (value_mode) {
            .keys_only => 0,
            .json_string => r.value.len + 8,
            .hex => r.value.len * 2 + 8,
        };
        est_bytes += r.key.len + val_est + 36;
    }
    var json: std.ArrayListUnmanaged(u8) = .empty;
    try json.ensureTotalCapacity(ctx.allocator, est_bytes);
    try json.append(ctx.allocator, '[');

    for (results, 0..) |r, i| {
        if (i > 0) try json.append(ctx.allocator, ',');
        try json.appendSlice(ctx.allocator, "{\"k\":\"");
        try appendJsonEscaped(&json, ctx.allocator, r.key);
        switch (value_mode) {
            .keys_only => {
                try json.appendSlice(ctx.allocator, "\",\"ts\":");
            },
            .json_string => {
                try json.appendSlice(ctx.allocator, "\",\"v\":\"");
                try appendJsonEscaped(&json, ctx.allocator, r.value);
                try json.appendSlice(ctx.allocator, "\",\"ts\":");
            },
            .hex => {
                try json.appendSlice(ctx.allocator, "\",\"v\":\"");
                try appendHex(&json, ctx.allocator, r.value);
                try json.appendSlice(ctx.allocator, "\",\"ts\":");
            },
        }
        var ts_buf: [20]u8 = undefined;
        const ts_str = std.fmt.bufPrint(&ts_buf, "{d}", .{r.timestamp}) catch "0";
        try json.appendSlice(ctx.allocator, ts_str);
        try json.append(ctx.allocator, '}');
    }

    try json.append(ctx.allocator, ']');
    return ctx.valueOwned(try json.toOwnedSlice(ctx.allocator));
}

fn appendHex(list: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, s: []const u8) !void {
    if (s.len == 0) return;
    const hex = "0123456789abcdef";
    try list.ensureUnusedCapacity(alloc, s.len * 2);
    for (s) |b| {
        list.appendAssumeCapacity(hex[b >> 4]);
        list.appendAssumeCapacity(hex[b & 0x0f]);
    }
}

/// Escape a string for safe JSON embedding.
fn appendJsonEscaped(list: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, s: []const u8) !void {
    var chunk_start: usize = 0;
    for (s, 0..) |c, i| {
        const esc: ?[]const u8 = switch (c) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            else => if (c < 0x20) "" else null,
        };
        if (esc) |e| {
            if (i > chunk_start) {
                try list.appendSlice(alloc, s[chunk_start..i]);
            }
            if (e.len > 0) {
                try list.appendSlice(alloc, e);
            } else {
                const hex = "0123456789abcdef";
                const u_esc = [6]u8{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 0x0f] };
                try list.appendSlice(alloc, &u_esc);
            }
            chunk_start = i + 1;
        }
    }
    if (chunk_start < s.len) {
        try list.appendSlice(alloc, s[chunk_start..]);
    }
}

test "EXEC scan supports keys_only and hex modes for binary values" {
    const testing = std.testing;
    const Store = @import("../storage/store.zig").Store;
    const Config = @import("../core/config.zig").Config;

    var store = try Store.init(testing.allocator, Config{ .persistence = .none });
    defer store.deinit();

    const raw = [_]u8{ 0x00, 0xde, 0xad, 0xbe, 0xef, 0xff };
    try store.setWithTimestamp("bin:1", &raw, false, 100);
    try store.setWithTimestamp("bin:2", "hi", false, 200);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    {
        const args = [_][]const u8{ "bin:", "10", "first", "keys_only" };
        var ctx = Ctx.init(&store, &args, arena.allocator(), null, null, null, null);
        defer ctx.deinit();
        const res = try execute(&ctx);
        try testing.expectEqualStrings("[{\"k\":\"bin:1\",\"ts\":100},{\"k\":\"bin:2\",\"ts\":200}]", res.value.?);
    }

    {
        const args = [_][]const u8{ "bin:", "10", "first", "hex" };
        var ctx = Ctx.init(&store, &args, arena.allocator(), null, null, null, null);
        defer ctx.deinit();
        const res = try execute(&ctx);
        try testing.expectEqualStrings("[{\"k\":\"bin:1\",\"v\":\"00deadbeefff\",\"ts\":100},{\"k\":\"bin:2\",\"v\":\"6869\",\"ts\":200}]", res.value.?);
    }
}
