//! Multi-threaded prefixed streaming, concurrent scan, prefix-root proof, and
//! pipelined WormWire TCP benchmark suite.
//!
//! Designed to measure realistic blockchain / multi-tenant workloads where
//! all keys share a common namespace prefix (e.g. "antelope:row:", "antelope:action:")
//! while concurrent readers execute prefix scans, cryptographic prefix roots,
//! and live PubSub fanout.

const std = @import("std");
const wormdb = @import("wormdb");

const compat = wormdb.core.compat;
const Store = wormdb.storage.Store;
const EventBus = wormdb.event.EventBus;
const TcpServer = wormdb.server.tcp.Server;
const wire = wormdb.protocol.wire;
const Command = wormdb.core.types.Command;
const prefix_root = wormdb.proof.prefix_root;
const scan_proc = wormdb.procedures.scan;
const Ctx = wormdb.procedures.context.Ctx;

fn nowNs() u64 {
    return @intCast(compat.nowNs());
}

fn printHeader(title: []const u8) void {
    std.debug.print("\n================================================================================\n", .{});
    std.debug.print("  {s}\n", .{title});
    std.debug.print("================================================================================\n", .{});
}

fn printRow(name: []const u8, ops: usize, elapsed_ns: u64, extra: []const u8) void {
    const elapsed_ms = @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000.0;
    const ns_per_op = if (ops > 0) @as(f64, @floatFromInt(elapsed_ns)) / @as(f64, @floatFromInt(ops)) else 0;
    const ops_per_sec = if (elapsed_ns > 0)
        (@as(f64, @floatFromInt(ops)) / @as(f64, @floatFromInt(elapsed_ns))) * 1_000_000_000.0
    else
        0;
    std.debug.print("  {s:<44} | {d:>10.1} ops/s | {d:>9.1} ns/op | {d:>7.2} ms {s}\n", .{
        name,
        ops_per_sec,
        ns_per_op,
        elapsed_ms,
        extra,
    });
}

fn percentileNs(samples: []u64, pct: f64) f64 {
    if (samples.len == 0) return 0;
    std.sort.pdq(u64, samples, {}, std.sort.asc(u64));
    const idx_f = (pct / 100.0) * @as(f64, @floatFromInt(samples.len - 1));
    const idx: usize = @intFromFloat(@round(idx_f));
    return @as(f64, @floatFromInt(samples[idx])) / 1_000.0; // microseconds
}

pub fn main() !void {
    const alloc = std.heap.c_allocator;

    std.debug.print("╔══════════════════════════════════════════════════════════════════════════════╗\n", .{});
    std.debug.print("║       WormDB Prefixed Multi-Thread, Proof & Pipelined Wire Benchmark        ║\n", .{});
    std.debug.print("╚══════════════════════════════════════════════════════════════════════════════╝\n", .{});

    try benchPrefixedConcurrentInserts(alloc);
    try benchMixedPrefixedWriteAndScan(alloc);
    try benchProofPrefixRoot(alloc);
    try benchScanProcedure(alloc);
    try benchTcpSequentialVsPipelined(alloc);
}

// ─────────────────────────────────────────────────────────────────────────────
// 1. 8-Thread New-Key Inserts: Spread First-Bytes vs. Shared Prefix ("antelope:")
// ─────────────────────────────────────────────────────────────────────────────
fn benchPrefixedConcurrentInserts(alloc: std.mem.Allocator) !void {
    printHeader("1. 8-THREAD NEW-KEY INSERTS (Spread First-Byte vs. Shared Prefix 'antelope:')");

    const THREADS: usize = 8;
    const PER_THREAD: usize = 25_000;
    const TOTAL: usize = THREADS * PER_THREAD;
    const val_128: []const u8 = &@as([128]u8, @splat(0x5a));

    // 1a. Spread across 8 distinct first bytes ('a'..'h')
    {
        var store = try Store.init(alloc, .{ .persistence = .none, .sync_writes = false });
        defer store.deinit();

        const keys = try alloc.alloc([]u8, TOTAL);
        defer {
            for (keys) |k| alloc.free(k);
            alloc.free(keys);
        }
        for (0..THREADS) |tid| {
            const first: u8 = @intCast('a' + tid);
            for (0..PER_THREAD) |i| {
                const hash_mix = (@as(u64, tid) *% 0x9e3779b97f4a7c15) ^ (@as(u64, i) *% 0xbf58476d1ce4e5b9);
                keys[tid * PER_THREAD + i] = try std.fmt.allocPrint(alloc, "{c}:row:22:{x:0>16}:{d:0>6}", .{ first, hash_mix, i });
            }
        }

        const Worker = struct {
            fn run(st: *Store, slice: [][]u8, val: []const u8) void {
                for (slice) |k| {
                    st.set(k, val, false) catch unreachable;
                }
            }
        };

        var threads: [THREADS]std.Thread = undefined;
        const t0 = nowNs();
        for (0..THREADS) |tid| {
            threads[tid] = try std.Thread.spawn(.{}, Worker.run, .{
                &store,
                keys[tid * PER_THREAD .. (tid + 1) * PER_THREAD],
                val_128,
            });
        }
        for (&threads) |*th| th.join();
        const t1 = nowNs();
        printRow("8T insert spread first-bytes (200k, 128B)", TOTAL, t1 - t0, "[8 distinct buckets]");
    }

    // 1b. Shared prefix "antelope:row:22:" (realistic single-chain namespace)
    {
        var store = try Store.init(alloc, .{ .persistence = .none, .sync_writes = false });
        defer store.deinit();

        const keys = try alloc.alloc([]u8, TOTAL);
        defer {
            for (keys) |k| alloc.free(k);
            alloc.free(keys);
        }
        for (0..THREADS) |tid| {
            for (0..PER_THREAD) |i| {
                const hash_mix = (@as(u64, tid) *% 0x9e3779b97f4a7c15) ^ (@as(u64, i) *% 0xbf58476d1ce4e5b9);
                keys[tid * PER_THREAD + i] = try std.fmt.allocPrint(alloc, "antelope:row:22:{x:0>16}:{d:0>6}", .{ hash_mix, i });
            }
        }

        const Worker = struct {
            fn run(st: *Store, slice: [][]u8, val: []const u8) void {
                for (slice) |k| {
                    st.set(k, val, false) catch unreachable;
                }
            }
        };

        var threads: [THREADS]std.Thread = undefined;
        const t0 = nowNs();
        for (0..THREADS) |tid| {
            threads[tid] = try std.Thread.spawn(.{}, Worker.run, .{
                &store,
                keys[tid * PER_THREAD .. (tid + 1) * PER_THREAD],
                val_128,
            });
        }
        for (&threads) |*th| th.join();
        const t1 = nowNs();
        printRow("8T insert SHARED 'antelope:row:22:' (200k)", TOTAL, t1 - t0, "[all key[0]=='a']");
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// 2. Mixed 4 Writers + 4 Concurrent Prefix Scan Readers under Shared Prefix
// ─────────────────────────────────────────────────────────────────────────────
fn benchMixedPrefixedWriteAndScan(alloc: std.mem.Allocator) !void {
    printHeader("2. MIXED 4 WRITERS + 4 SCAN READERS UNDER SHARED PREFIX ('antelope:')");

    var store = try Store.init(alloc, .{ .persistence = .none, .sync_writes = false });
    defer store.deinit();

    const val_128: []const u8 = &@as([128]u8, @splat(0x42));
    // Pre-seed 20,000 action keys + 20,000 row keys under "antelope:"
    for (0..20_000) |i| {
        var kb: [64]u8 = undefined;
        const ak = std.fmt.bufPrint(&kb, "antelope:action:{d:0>8}:{d:0>8}", .{ 5_000_000 + i / 4, i }) catch unreachable;
        try store.set(ak, val_128, false);
        const rk = std.fmt.bufPrint(&kb, "antelope:row:22:{x:0>16}", .{@as(u64, i) *% 0x9e3779b97f4a7c15}) catch unreachable;
        try store.set(rk, val_128, false);
    }

    const WRITERS: usize = 4;
    const READERS: usize = 4;
    const WRITES_PER_THREAD: usize = 20_000;
    const TOTAL_WRITES: usize = WRITERS * WRITES_PER_THREAD;

    const write_keys = try alloc.alloc([]u8, TOTAL_WRITES);
    defer {
        for (write_keys) |k| alloc.free(k);
        alloc.free(write_keys);
    }
    for (0..WRITERS) |tid| {
        for (0..WRITES_PER_THREAD) |i| {
            const mix = (@as(u64, tid + 1) *% 0xd6e8feb86659fd93) ^ (@as(u64, i) *% 0xa0761d6478bd642f);
            write_keys[tid * WRITES_PER_THREAD + i] = try std.fmt.allocPrint(
                alloc,
                "antelope:row:22:{x:0>16}:{d:0>5}",
                .{ mix, i },
            );
        }
    }

    var writers_done = std.atomic.Value(bool).init(false);
    var total_scans = std.atomic.Value(usize).init(0);

    const ReaderStats = struct {
        samples: std.ArrayListUnmanaged(u64) = .empty,
    };
    var reader_stats: [READERS]ReaderStats = @splat(.{});
    defer for (&reader_stats) |*rs| rs.samples.deinit(alloc);

    const WriterFn = struct {
        fn run(st: *Store, slice: [][]u8, val: []const u8) void {
            for (slice) |k| {
                st.set(k, val, false) catch unreachable;
            }
        }
    };

    const ReaderFn = struct {
        fn run(st: *Store, done: *std.atomic.Value(bool), counter: *std.atomic.Value(usize), stats: *ReaderStats, a: std.mem.Allocator) void {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            while (!done.load(.acquire)) {
                _ = arena.reset(.retain_capacity);
                const t0 = nowNs();
                const res = st.scanPrefix("antelope:action:", 40, arena.allocator()) catch unreachable;
                std.mem.doNotOptimizeAway(res.len);
                const dt = nowNs() - t0;
                stats.samples.append(a, dt) catch {};
                _ = counter.fetchAdd(1, .monotonic);
            }
        }
    };

    var r_threads: [READERS]std.Thread = undefined;
    var w_threads: [WRITERS]std.Thread = undefined;

    const t0 = nowNs();
    for (0..READERS) |rid| {
        r_threads[rid] = try std.Thread.spawn(.{}, ReaderFn.run, .{
            &store,
            &writers_done,
            &total_scans,
            &reader_stats[rid],
            alloc,
        });
    }
    for (0..WRITERS) |wid| {
        w_threads[wid] = try std.Thread.spawn(.{}, WriterFn.run, .{
            &store,
            write_keys[wid * WRITES_PER_THREAD .. (wid + 1) * WRITES_PER_THREAD],
            val_128,
        });
    }
    for (&w_threads) |*th| th.join();
    const t_write_end = nowNs();
    writers_done.store(true, .release);
    for (&r_threads) |*th| th.join();

    var all_samples: std.ArrayListUnmanaged(u64) = .empty;
    defer all_samples.deinit(alloc);
    for (&reader_stats) |*rs| {
        try all_samples.appendSlice(alloc, rs.samples.items);
    }

    const scans = total_scans.load(.monotonic);
    const p50_us = percentileNs(all_samples.items, 50.0);
    const p95_us = percentileNs(all_samples.items, 95.0);
    const p99_us = percentileNs(all_samples.items, 99.0);

    printRow("4W writers (80k shared-prefix inserts)", TOTAL_WRITES, t_write_end - t0, "");
    var buf: [96]u8 = undefined;
    const lat_str = std.fmt.bufPrint(&buf, "[p50={d:.1}us p95={d:.1}us p99={d:.1}us]", .{ p50_us, p95_us, p99_us }) catch "";
    printRow("4R concurrent scanPrefix(40) readers", scans, t_write_end - t0, lat_str);
}

// ─────────────────────────────────────────────────────────────────────────────
// 3. Cryptographic proof_prefix_root over 10k and 50k Prefixed Entries
// ─────────────────────────────────────────────────────────────────────────────
fn benchProofPrefixRoot(alloc: std.mem.Allocator) !void {
    printHeader("3. CRYPTOGRAPHIC proof_prefix_root (10k and 50k Prefixed Keys, 128B val)");

    const val_128: []const u8 = &@as([128]u8, @splat(0x7c));

    inline for (.{ 10_000, 50_000 }) |count| {
        var store = try Store.init(alloc, .{ .persistence = .none, .sync_writes = false });
        defer store.deinit();

        for (0..count) |i| {
            var kb: [64]u8 = undefined;
            const k = std.fmt.bufPrint(&kb, "antelope:action:{d:0>8}:{d:0>8}", .{ 5_700_000 + i / 2, i }) catch unreachable;
            try store.set(k, val_128, false);
        }

        const iters: usize = if (count == 10_000) 20 else 5;
        var root_hex: [16]u8 = undefined;
        const t0 = nowNs();
        for (0..iters) |_| {
            const summary = try prefix_root.compute(alloc, &store, "antelope:action:", 0);
            std.debug.assert(summary.entry_count == count);
            _ = std.fmt.bufPrint(&root_hex, "{x:0>16}", .{std.mem.readInt(u64, summary.root[0..8], .big)}) catch {};
        }
        const t1 = nowNs();

        var label_buf: [64]u8 = undefined;
        const label = std.fmt.bufPrint(&label_buf, "proof_prefix_root ({d} keys x{d})", .{ count, iters }) catch "";
        var extra_buf: [48]u8 = undefined;
        const extra = std.fmt.bufPrint(&extra_buf, "[{d:.2} ms/call root={s}..]", .{
            @as(f64, @floatFromInt(t1 - t0)) / 1_000_000.0 / @as(f64, @floatFromInt(iters)),
            root_hex[0..8],
        }) catch "";
        printRow(label, iters, t1 - t0, extra);
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// 4. EXEC scan Procedure Throughput (50 entries with binary payloads)
// ─────────────────────────────────────────────────────────────────────────────
fn benchScanProcedure(alloc: std.mem.Allocator) !void {
    printHeader("4. EXEC scan PROCEDURE (40 binary-valued keys x 2,000 calls)");

    var store = try Store.init(alloc, .{ .persistence = .none, .sync_writes = false });
    defer store.deinit();

    var bin_val: [230]u8 = undefined;
    for (0..bin_val.len) |i| bin_val[i] = @intCast((i * 37) & 0xff);

    for (0..2_000) |i| {
        var kb: [64]u8 = undefined;
        const k = std.fmt.bufPrint(&kb, "antelope:action:{d:0>8}:{d:0>8}", .{ 5_720_000 + i, 48_000_000 + i }) catch unreachable;
        try store.set(k, &bin_val, false);
    }

    const ITERS: usize = 2_000;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    const cases = [_]struct { label: []const u8, args: []const []const u8 }{
        .{ .label = "EXEC scan 'antelope:action:' 40 last", .args = &.{ "antelope:action:", "40", "last" } },
        .{ .label = "EXEC scan ... 40 last hex (binary-safe)", .args = &.{ "antelope:action:", "40", "last", "hex" } },
        .{ .label = "EXEC scan ... 40 last keys_only", .args = &.{ "antelope:action:", "40", "last", "keys_only" } },
    };

    for (cases) |c| {
        var total_bytes: usize = 0;
        const t0 = nowNs();
        for (0..ITERS) |_| {
            _ = arena.reset(.retain_capacity);
            var ctx = Ctx.init(&store, c.args, arena.allocator(), null, null, null, null);
            defer ctx.deinit();
            const res = try scan_proc.execute(&ctx);
            total_bytes += res.value.?.len;
        }
        const t1 = nowNs();
        var extra_buf: [48]u8 = undefined;
        const extra = std.fmt.bufPrint(&extra_buf, "[avg {d} B/resp]", .{total_bytes / ITERS}) catch "";
        printRow(c.label, ITERS, t1 - t0, extra);
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// 5. Real WormWire TCP: Sequential vs. Per-Block Pipelined Ingestion
// ─────────────────────────────────────────────────────────────────────────────
const ReadyCtx = struct {
    port: std.atomic.Value(u16) = std.atomic.Value(u16).init(0),
    fn onListening(raw: ?*anyopaque, port: u16) void {
        const self: *ReadyCtx = @ptrCast(@alignCast(raw.?));
        self.port.store(port, .release);
    }
};

fn writeAllStream(stream: *compat.net.Stream, data: []const u8) !void {
    try stream.writeAll(data);
}

fn readExactStream(stream: *compat.net.Stream, buf: []u8) !void {
    var off: usize = 0;
    while (off < buf.len) {
        const n = try stream.read(buf[off..]);
        if (n == 0) return error.EndOfStream;
        off += n;
    }
}

fn readResponseFrame(stream: *compat.net.Stream, scratch: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator) !u8 {
    var hdr: [5]u8 = undefined;
    try readExactStream(stream, &hdr);
    const len = std.mem.readInt(u32, hdr[1..5], .big);
    if (len > 0) {
        try scratch.resize(alloc, len);
        try readExactStream(stream, scratch.items);
    }
    return hdr[0];
}

fn appendSetFrame(out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, key: []const u8, val: []const u8) !void {
    const payload_len: u32 = @intCast(1 + 4 + key.len + 4 + val.len);
    try out.ensureUnusedCapacity(alloc, 5 + payload_len);
    out.appendAssumeCapacity(@intFromEnum(wire.CommandId.set));
    var len_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_be, payload_len, .big);
    out.appendSliceAssumeCapacity(&len_be);
    out.appendAssumeCapacity(0x00);
    std.mem.writeInt(u32, &len_be, @intCast(key.len), .big);
    out.appendSliceAssumeCapacity(&len_be);
    out.appendSliceAssumeCapacity(key);
    std.mem.writeInt(u32, &len_be, @intCast(val.len), .big);
    out.appendSliceAssumeCapacity(&len_be);
    out.appendSliceAssumeCapacity(val);
}

fn appendPubFrame(out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, ch: []const u8, msg: []const u8) !void {
    const payload_len: u32 = @intCast(4 + ch.len + 4 + msg.len);
    try out.ensureUnusedCapacity(alloc, 5 + payload_len);
    out.appendAssumeCapacity(@intFromEnum(wire.CommandId.publish));
    var len_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_be, payload_len, .big);
    out.appendSliceAssumeCapacity(&len_be);
    std.mem.writeInt(u32, &len_be, @intCast(ch.len), .big);
    out.appendSliceAssumeCapacity(&len_be);
    out.appendSliceAssumeCapacity(ch);
    std.mem.writeInt(u32, &len_be, @intCast(msg.len), .big);
    out.appendSliceAssumeCapacity(&len_be);
    out.appendSliceAssumeCapacity(msg);
}

fn benchTcpSequentialVsPipelined(alloc: std.mem.Allocator) !void {
    printHeader("5. REAL WORMWIRE TCP: SEQUENTIAL (20 RTT/blk) vs. PIPELINED (1 RTT/blk)");

    var store = try Store.init(alloc, .{ .persistence = .none, .sync_writes = false });
    defer store.deinit();

    var event_bus = EventBus.init(alloc);
    defer event_bus.deinit();

    var ready = ReadyCtx{};
    var srv = TcpServer.init(alloc, &store, &event_bus, .{
        .bind_address = "127.0.0.1",
        .port = 0,
        .auth_enforce = false,
        .on_listening = ReadyCtx.onListening,
        .on_listening_ctx = &ready,
    });
    defer srv.deinit();

    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(s: *TcpServer) void {
            s.run() catch {};
        }
    }.run, .{&srv});
    while (ready.port.load(.acquire) == 0) {
        std.Thread.yield() catch {};
    }
    const port = ready.port.load(.acquire);
    const addr = compat.net.Address.initIp4(.{ 127, 0, 0, 1 }, port);
    defer {
        srv.stop();
        if (compat.net.tcpConnectToAddress(addr)) |s| {
            var wake = s;
            wake.close();
        } else |_| {}
        srv_thread.join();
    }

    const BLOCKS: usize = 500;
    const OPS_PER_BLOCK: usize = 20; // 18 mutations/actions + meta:head + PUB
    const TOTAL_OPS: usize = BLOCKS * OPS_PER_BLOCK;
    const val_128: []const u8 = &@as([128]u8, @splat(0x33));

    // 5a. Sequential 1 RTT per op
    {
        var stream = try compat.net.tcpConnectToAddress(addr);
        defer stream.close();
        compat.setNoDelay(stream.getHandle());
        try writeAllStream(&stream, &wire.WIRE_MAGIC);

        var frame: std.ArrayListUnmanaged(u8) = .empty;
        defer frame.deinit(alloc);
        var scratch: std.ArrayListUnmanaged(u8) = .empty;
        defer scratch.deinit(alloc);

        const t0 = nowNs();
        for (0..BLOCKS) |blk| {
            for (0..18) |m| {
                frame.clearRetainingCapacity();
                var kb: [64]u8 = undefined;
                const k = std.fmt.bufPrint(&kb, "antelope:row:22:{d:0>8}:{d:0>2}", .{ blk, m }) catch unreachable;
                try appendSetFrame(&frame, alloc, k, val_128);
                try writeAllStream(&stream, frame.items);
                _ = try readResponseFrame(&stream, &scratch, alloc);
            }
            frame.clearRetainingCapacity();
            try appendSetFrame(&frame, alloc, "antelope:meta:head", "{\"block_num\":1}");
            try writeAllStream(&stream, frame.items);
            _ = try readResponseFrame(&stream, &scratch, alloc);

            frame.clearRetainingCapacity();
            try appendPubFrame(&frame, alloc, "antelope:events", "{\"event\":\"block_applied\"}");
            try writeAllStream(&stream, frame.items);
            _ = try readResponseFrame(&stream, &scratch, alloc);
        }
        const t1 = nowNs();
        var extra_buf: [48]u8 = undefined;
        const bps = (@as(f64, @floatFromInt(BLOCKS)) / @as(f64, @floatFromInt(t1 - t0))) * 1_000_000_000.0;
        const extra = std.fmt.bufPrint(&extra_buf, "[{d:.0} blk/s]", .{bps}) catch "";
        printRow("TCP Sequential 1-RTT/op (500 blk, 10k ops)", TOTAL_OPS, t1 - t0, extra);
    }

    // 5b. Pipelined 1 TCP write/flush per 20-op block
    {
        var stream = try compat.net.tcpConnectToAddress(addr);
        defer stream.close();
        compat.setNoDelay(stream.getHandle());
        try writeAllStream(&stream, &wire.WIRE_MAGIC);

        var batch: std.ArrayListUnmanaged(u8) = .empty;
        defer batch.deinit(alloc);
        var scratch: std.ArrayListUnmanaged(u8) = .empty;
        defer scratch.deinit(alloc);

        const t0 = nowNs();
        for (0..BLOCKS) |blk| {
            batch.clearRetainingCapacity();
            for (0..18) |m| {
                var kb: [64]u8 = undefined;
                const k = std.fmt.bufPrint(&kb, "antelope:row:22:p:{d:0>8}:{d:0>2}", .{ blk, m }) catch unreachable;
                try appendSetFrame(&batch, alloc, k, val_128);
            }
            try appendSetFrame(&batch, alloc, "antelope:meta:head", "{\"block_num\":1}");
            try appendPubFrame(&batch, alloc, "antelope:events", "{\"event\":\"block_applied\"}");
            try writeAllStream(&stream, batch.items);
            for (0..OPS_PER_BLOCK) |_| {
                _ = try readResponseFrame(&stream, &scratch, alloc);
            }
        }
        const t1 = nowNs();
        var extra_buf: [48]u8 = undefined;
        const bps = (@as(f64, @floatFromInt(BLOCKS)) / @as(f64, @floatFromInt(t1 - t0))) * 1_000_000_000.0;
        const extra = std.fmt.bufPrint(&extra_buf, "[{d:.0} blk/s]", .{bps}) catch "";
        printRow("TCP Pipelined 1-RTT/blk (500 blk, 10k ops)", TOTAL_OPS, t1 - t0, extra);
    }

    // 5c. Pipelined Multi-Block Burst (10 blocks = 200 ops per TCP flush)
    {
        var stream = try compat.net.tcpConnectToAddress(addr);
        defer stream.close();
        compat.setNoDelay(stream.getHandle());
        try writeAllStream(&stream, &wire.WIRE_MAGIC);

        var batch: std.ArrayListUnmanaged(u8) = .empty;
        defer batch.deinit(alloc);
        var scratch: std.ArrayListUnmanaged(u8) = .empty;
        defer scratch.deinit(alloc);

        const BURST: usize = 10;
        const t0 = nowNs();
        var blk: usize = 0;
        while (blk < BLOCKS) : (blk += BURST) {
            batch.clearRetainingCapacity();
            const end = @min(blk + BURST, BLOCKS);
            var sent: usize = 0;
            for (blk..end) |b| {
                for (0..18) |m| {
                    var kb: [64]u8 = undefined;
                    const k = std.fmt.bufPrint(&kb, "antelope:row:22:b:{d:0>8}:{d:0>2}", .{ b, m }) catch unreachable;
                    try appendSetFrame(&batch, alloc, k, val_128);
                    sent += 1;
                }
                try appendSetFrame(&batch, alloc, "antelope:meta:head", "{\"block_num\":1}");
                sent += 1;
                try appendPubFrame(&batch, alloc, "antelope:events", "{\"event\":\"block_applied\"}");
                sent += 1;
            }
            try writeAllStream(&stream, batch.items);
            for (0..sent) |_| {
                _ = try readResponseFrame(&stream, &scratch, alloc);
            }
        }
        const t1 = nowNs();
        var extra_buf: [48]u8 = undefined;
        const bps = (@as(f64, @floatFromInt(BLOCKS)) / @as(f64, @floatFromInt(t1 - t0))) * 1_000_000_000.0;
        const extra = std.fmt.bufPrint(&extra_buf, "[{d:.0} blk/s]", .{bps}) catch "";
        printRow("TCP Pipelined 10-blk burst (500 blk, 10k)", TOTAL_OPS, t1 - t0, extra);
    }
}
