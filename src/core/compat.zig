//! Zig 0.16 compatibility helpers for WormDB
//!
//! Thin wrappers around APIs that changed in Zig 0.16 to minimize
//! code churn across the codebase.

const std = @import("std");
const builtin = @import("builtin");

/// True on a target with no atomic instructions wider than 32 bits — wasm32 without the
/// threads proposal is the case that matters here. `std.atomic.Value(u64)` refuses to
/// compile there, so u64 state (HLC timestamps, proof counters, publish counts) needs a
/// guarded fallback rather than a compiler error.
pub const narrow_atomics = builtin.cpu.arch.isWasm() and !builtin.cpu.has(.wasm, .atomics);

/// True when the target cannot do 64-bit atomics. On wasm that is ALWAYS the case: the
/// threads proposal gives 32-bit atomic ops (and the wait/wake instructions) but Zig does not
/// expose 64-bit wasm atomics, so `std.atomic.Value(u64)` is a compile error there either way.
/// Kept separate from `narrow_atomics`, which is about the wait/wake instructions.
pub const narrow_u64_atomics = builtin.cpu.arch.isWasm();

/// True on any wasm target. Used to exclude the cluster/server graph, which wasm cannot
/// compile at all (meshguard's sockets and locks), regardless of whether the atomics feature
/// is enabled. Distinct from `narrow_atomics`, which is only about the wait instructions.
pub const wasm_target = builtin.cpu.arch.isWasm();

/// A u64 cell that is a real atomic where the target can do 64-bit atomics, and a
/// mutex-guarded plain value where it cannot.
///
/// Every u64 shared between threads goes through this type so a new call site cannot
/// reintroduce the compile failure: on wasm32 the operations take a lock, on 64-bit
/// targets they are exactly the atomic they used to be. The API is deliberately the
/// subset WormDB uses — load, store, add, and a compare-and-swap loop — not all of
/// std.atomic, so the fallback stays small and auditable.
pub const AtomicU64 = if (narrow_u64_atomics) struct {
    value: u64 = 0,
    lock: Mutex = .{},

    const Self = @This();

    pub fn init(value: u64) Self {
        return .{ .value = value };
    }

    pub fn load(self: *Self, comptime order: std.builtin.AtomicOrder) u64 {
        _ = order;
        self.lock.lock();
        defer self.lock.unlock();
        return self.value;
    }

    pub fn store(self: *Self, value: u64, comptime order: std.builtin.AtomicOrder) void {
        _ = order;
        self.lock.lock();
        defer self.lock.unlock();
        self.value = value;
    }

    /// Returns the value the cell held before the add.
    pub fn fetchSub(self: *Self, operand: u64, comptime order: std.builtin.AtomicOrder) u64 {
        _ = order;
        self.lock.lock();
        defer self.lock.unlock();
        const previous = self.value;
        self.value -%= operand;
        return previous;
    }

    pub fn fetchAdd(self: *Self, operand: u64, comptime order: std.builtin.AtomicOrder) u64 {
        _ = order;
        self.lock.lock();
        defer self.lock.unlock();
        const before = self.value;
        self.value +%= operand;
        return before;
    }

    /// `null` on success, the current value on failure, matching std.atomic's contract so
    /// a CAS loop written against std.atomic.Value works unchanged.
    pub fn cmpxchgWeak(self: *Self, expected: u64, new: u64, comptime success: std.builtin.AtomicOrder, comptime fail: std.builtin.AtomicOrder) ?u64 {
        _ = success;
        _ = fail;
        self.lock.lock();
        defer self.lock.unlock();
        if (self.value != expected) return self.value;
        self.value = new;
        return null;
    }
} else std.atomic.Value(u64);

/// How the engine starts a thread.
///
/// On Windows the stack size asked for is what the thread's stack commits up
/// front, and Zig's default asks for 16 MiB: a server with 48 workers held
/// about 1 GB of commit charge for stacks it never touched. How far a stack
/// may grow is another matter: that is the reserve in the executable's own
/// header, 16 MiB as Zig links it, unless more is asked for here. So asking
/// for little costs no depth, and the stack grows as it is used, as it does
/// on every other system. In a library the header is the host program's, and
/// the default stays.
pub const thread_start: std.Thread.SpawnConfig = if (builtin.os.tag == .windows and builtin.output_mode == .Exe)
    .{ .stack_size = 64 * 1024 }
else
    .{};

/// A convenience Mutex wrapper using the global single-threaded Io instance.
/// In 0.16, std.Io.Mutex.lock/unlock require an Io parameter.
/// This wrapper provides the old `.lock()` / `.unlock()` API that WormDB uses
/// extensively in shard mutexes and WAL enqueue protection.
pub const Mutex = struct {
    // On a narrow-atomics target there is nothing to serialise against, and std.Io.Mutex
    // lowers to an atomic wait instruction wasm does not have, so this is inert there.
    inner: if (narrow_atomics) struct {} else std.Io.Mutex = if (narrow_atomics) .{} else .init,

    pub fn lock(self: *Mutex) void {
        if (comptime narrow_atomics) return;
        self.inner.lockUncancelable(io());
    }

    pub fn unlock(self: *Mutex) void {
        if (comptime narrow_atomics) return;
        self.inner.unlock(io());
    }

    pub fn tryLock(self: *Mutex) bool {
        if (comptime narrow_atomics) return true;
        return self.inner.tryLock();
    }
};

/// RwLock compatibility wrapper using the global blocking Io instance.
pub const RwLock = struct {
    // Same as Mutex: inert on a narrow-atomics target.
    inner: if (narrow_atomics) struct {} else std.Io.RwLock = if (narrow_atomics) .{} else .init,

    pub fn lock(self: *RwLock) void {
        if (comptime narrow_atomics) return;
        self.inner.lockUncancelable(io());
    }

    pub fn unlock(self: *RwLock) void {
        if (comptime narrow_atomics) return;
        self.inner.unlock(io());
    }

    pub fn lockShared(self: *RwLock) void {
        if (comptime narrow_atomics) return;
        self.inner.lockSharedUncancelable(io());
    }

    pub fn unlockShared(self: *RwLock) void {
        if (comptime narrow_atomics) return;
        self.inner.unlockShared(io());
    }
};

/// Cache-line-padded sharded reader-writer lock for high-contention read-mostly paths
/// (e.g. `NamespaceRegistry` and `NamespaceIndex`).
///
/// Readers increment only their thread-local 64-byte-aligned 32-bit slot, avoiding
/// cross-core atomic RMW cache-line bouncing on multi-CCD CPUs. Writers acquire an
/// internal `writer_mutex`, set `writer_state` to block new readers (preventing writer
/// starvation), and drain all `NUM_SLOTS` reader slots before entering the critical section.
///
/// Uses only 32-bit atomics (`u32`) and compiles to an inert no-op when `narrow_atomics`
/// or `builtin.single_threaded` is true (`wasm32-wasi` compatible).
pub const ShardedRwLock = struct {
    pub const NUM_SLOTS: usize = 16;
    const no_sync = narrow_atomics or builtin.single_threaded;

    const ReaderSlot = struct {
        count: std.atomic.Value(u32) align(64) = .init(0),
    };

    const Inner = struct {
        slots: [NUM_SLOTS]ReaderSlot = @splat(.{}),
        /// 0 = unlocked, 1 = writer active/draining, 2 = writer active + >=1 reader parked.
        writer_state: std.atomic.Value(u32) align(64) = .init(0),
        writer_mutex: Mutex = .{},
    };

    inner: if (no_sync) struct {} else Inner = .{},

    const SlotAssign = struct {
        var next_slot: std.atomic.Value(u32) = .init(0);
        threadlocal var tls_slot_plus_one: u32 = 0;

        inline fn current() usize {
            const cached = tls_slot_plus_one;
            if (cached != 0) return @intCast(cached - 1);
            const assigned: u32 = next_slot.fetchAdd(1, .monotonic) & @as(u32, @intCast(NUM_SLOTS - 1));
            tls_slot_plus_one = assigned + 1;
            return @intCast(assigned);
        }
    };

    pub fn lockShared(self: *ShardedRwLock) void {
        if (comptime no_sync) return else {
            const slot = &self.inner.slots[SlotAssign.current()].count;
            while (true) {
                if (self.inner.writer_state.load(.acquire) != 0) {
                    self.waitForWriter();
                }

                // Dekker publish: seq_cst RMW on this thread's private slot followed by
                // seq_cst load of writer_state guarantees mutual exclusion with a writer's
                // seq_cst store to writer_state followed by seq_cst drain of every slot.
                _ = slot.fetchAdd(1, .seq_cst);
                if (self.inner.writer_state.load(.seq_cst) == 0) {
                    return;
                }

                // A writer raced in: back off our slot and wake it if it is draining us.
                const prev = slot.fetchSub(1, .seq_cst);
                if (prev == 1) {
                    Futex.wake(slot, 1);
                }
                self.waitForWriter();
            }
        }
    }

    pub fn unlockShared(self: *ShardedRwLock) void {
        if (comptime no_sync) return else {
            const slot = &self.inner.slots[SlotAssign.current()].count;
            const prev = slot.fetchSub(1, .seq_cst);
            // Hot path: writer_state remains in Shared (S) cache state across all cores.
            if (prev == 1 and self.inner.writer_state.load(.seq_cst) != 0) {
                Futex.wake(slot, 1);
            }
        }
    }

    pub fn lock(self: *ShardedRwLock) void {
        if (comptime no_sync) return else {
            self.inner.writer_mutex.lock();
            self.inner.writer_state.store(1, .seq_cst);

            for (&self.inner.slots) |*slot| {
                var spins: u32 = 0;
                while (true) {
                    const cur = slot.count.load(.seq_cst);
                    if (cur == 0) break;
                    if (spins < 64) {
                        std.atomic.spinLoopHint();
                        spins += 1;
                    } else if (spins < 80) {
                        std.Thread.yield() catch {};
                        spins += 1;
                    } else {
                        Futex.timedWait(&slot.count, cur, 1_000_000);
                    }
                }
            }
        }
    }

    pub fn unlock(self: *ShardedRwLock) void {
        if (comptime no_sync) return else {
            const prev = self.inner.writer_state.swap(0, .seq_cst);
            if (prev == 2) {
                Futex.wake(&self.inner.writer_state, std.math.maxInt(i32));
            }
            self.inner.writer_mutex.unlock();
        }
    }

    fn waitForWriter(self: *ShardedRwLock) void {
        if (comptime no_sync) return else {
            var spins: u32 = 0;
            while (true) {
                const ws = self.inner.writer_state.load(.acquire);
                if (ws == 0) return;
                if (spins < 32) {
                    std.atomic.spinLoopHint();
                    spins += 1;
                    continue;
                }
                if (ws == 1) {
                    _ = self.inner.writer_state.cmpxchgStrong(1, 2, .acq_rel, .acquire);
                }
                if (self.inner.writer_state.load(.acquire) == 2) {
                    Futex.timedWait(&self.inner.writer_state, 2, 1_000_000);
                }
            }
        }
    }
};

/// Futex compatibility wrapper.
/// In 0.16, std.Thread.Futex moved to std.Io.futexWait/futexWake.
pub const Futex = struct {
    pub fn timedWait(ptr: *std.atomic.Value(u32), expected: u32, timeout_ns: anytype) void {
        // No atomic wait instruction on wasm, and in a single-threaded build there is no other
        // thread to wait for. The caller re-checks its condition.
        // What keeps `futexWaitTimeout` (which emits `memory.atomic.wait32`) out of the build is that
        // the condition is `comptime`, so the other branch isn't analysed on this target; a RUNTIME
        // condition would leave it analysed. The `else` only makes the two paths explicit.
        if (comptime narrow_atomics) return else {
            const zio = io();
            const timeout = std.Io.Timeout{
                .duration = .{
                    .raw = .fromNanoseconds(@intCast(timeout_ns)),
                    .clock = .awake,
                },
            };
            zio.futexWaitTimeout(u32, &ptr.raw, expected, timeout) catch {};
        }
    }

    pub fn wake(ptr: *std.atomic.Value(u32), count: u32) void {
        if (comptime narrow_atomics) return else {
            const zio = io();
            zio.futexWake(u32, &ptr.raw, count);
        }
    }
};

/// Returns a blocking Io instance for synchronous operations.
/// Uses the global single-threaded Threaded instance.
pub inline fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// Returns the current working directory as an Io.Dir.
pub inline fn cwd() std.Io.Dir {
    return std.Io.Dir.cwd();
}

/// File I/O helpers wrapping 0.16's Io-based APIs with the blocking Io instance.
/// Provides the old writeAll/readAll/close/sync API that WormDB uses extensively.
pub const File = struct {
    pub fn writeAll(file: std.Io.File, data: []const u8) !void {
        try file.writeStreamingAll(io(), data);
    }

    pub fn readAll(file: std.Io.File, buf: []u8) !usize {
        // Use the streaming reader so successive readAll calls advance the
        // shared file-seek position (positional reader always reads from
        // offset 0, which breaks incremental parsing of WAL / snapshot).
        var reader = file.readerStreaming(io(), &.{});
        var total: usize = 0;
        while (total < buf.len) {
            const slice = reader.interface.readSliceShort(buf[total..]) catch |err| switch (err) {
                error.ReadFailed => return if (reader.err) |e| e else error.InputOutput,
            };
            if (slice == 0) break;
            total += slice;
        }
        return total;
    }

    /// Read into `buf` from `offset`, leaving the handle's own position alone, so several
    /// handles (or threads) can read different parts of one file. Returns how many bytes
    /// were read: fewer than `buf.len` only at the end of the file.
    pub fn readPositionalAll(file: std.Io.File, buf: []u8, offset: u64) !usize {
        return file.readPositionalAll(io(), buf, offset);
    }

    pub fn close(file: std.Io.File) void {
        file.close(io());
    }

    pub fn sync(file: std.Io.File) !void {
        try file.sync(io());
    }

    pub fn stat(file: std.Io.File) !std.Io.File.Stat {
        return file.stat(io());
    }

    pub fn stdout() std.Io.File {
        return std.Io.File.stdout();
    }

    pub fn seekTo(file: std.Io.File, offset: u64) !void {
        const zio = io();
        try zio.vtable.fileSeekTo(zio.userdata, file, offset);
    }

    pub fn seekBy(file: std.Io.File, offset: i64) !void {
        const zio = io();
        try zio.vtable.fileSeekBy(zio.userdata, file, offset);
    }

    pub fn setLength(file: std.Io.File, new_length: u64) !void {
        try file.setLength(io(), new_length);
    }
};

/// Dir I/O helpers wrapping 0.16's Io-based APIs.
pub const Dir = struct {
    pub fn openFile(dir: std.Io.Dir, path: []const u8, opts: std.Io.Dir.OpenFileOptions) !std.Io.File {
        return dir.openFile(io(), path, opts);
    }

    pub fn createFile(dir: std.Io.Dir, path: []const u8, opts: std.Io.Dir.CreateFileOptions) !std.Io.File {
        return dir.createFile(io(), path, opts);
    }

    pub fn rename(dir: std.Io.Dir, old: []const u8, new: []const u8) !void {
        return dir.rename(old, dir, new, io());
    }

    pub fn makePath(dir: std.Io.Dir, path: []const u8) !void {
        return dir.createDirPath(io(), path);
    }

    pub fn deleteFile(dir: std.Io.Dir, path: []const u8) !void {
        return dir.deleteFile(io(), path);
    }

    /// Flush directory metadata for the parent directory of `path` so a preceding
    /// atomic rename is durable across crash/power loss.
    ///
    /// On Windows, NTFS journals rename metadata and rejects `NtFlushBuffersFile`
    /// on read-only directory handles, so this is a no-op there. On POSIX/WASI,
    /// opening with `.iterate = true` guarantees a readable directory fd (never
    /// `O_PATH` on Linux, which `fsync` rejects with `EBADF`).
    pub fn syncParent(dir: std.Io.Dir, path: []const u8) !void {
        if (comptime builtin.os.tag == .windows) return;
        const parent_path = std.fs.path.dirname(path) orelse ".";
        var parent_dir = try dir.openDir(io(), parent_path, .{ .iterate = true });
        defer parent_dir.close(io());
        try File.sync(.{ .handle = parent_dir.handle, .flags = .{ .nonblocking = false } });
    }

    /// Replacement for removed 0.15 `Dir.realpathAlloc(allocator, sub_path)`.
    /// Returns a caller-owned absolute path.
    pub fn realPathAlloc(dir: std.Io.Dir, allocator: std.mem.Allocator, sub_path: []const u8) ![]u8 {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const n = try dir.realPathFile(io(), sub_path, &buffer);
        return allocator.dupe(u8, buffer[0..n]);
    }
};

/// Current timestamp in milliseconds since UNIX epoch.
/// Replaces removed `std.time.milliTimestamp`. Uses the 0.16 `std.Io` clock
/// vtable so it works on every platform (the old `std.c.clock_gettime` path
/// did not compile for the Windows ABI).
pub fn nowMs() i64 {
    return std.Io.Timestamp.now(io(), .real).toMilliseconds();
}

/// Current monotonic timestamp in nanoseconds.
/// Replaces removed `std.time.nanoTimestamp`. `.awake` is the monotonic clock
/// (CLOCK_MONOTONIC on Linux), matching the previous implementation.
pub fn nowNs() i128 {
    return @intCast(std.Io.Timestamp.now(io(), .awake).toNanoseconds());
}

/// Fill `buf` with cryptographically secure random bytes.
/// Replaces removed `std.crypto.random.bytes`.
pub fn randomBytes(buf: []u8) void {
    io().random(buf);
}

/// Safe integer-to-enum conversion. Replaces removed `std.meta.intToEnum`.
/// Returns `error.InvalidEnumTag` if `tag` does not correspond to a valid field.
pub fn intToEnum(comptime E: type, tag: anytype) error{InvalidEnumTag}!E {
    const tag_int: @typeInfo(E).@"enum".tag_type = @intCast(tag);
    const info = @typeInfo(E).@"enum";
    inline for (info.field_values) |val| {
        if (val == tag_int) return @as(E, @fromBackingInt(tag_int));
    }
    return error.InvalidEnumTag;
}

/// Raw libc socket() wrapper. `posix.socket` was removed in Zig 0.16.
pub fn socket(domain: u32, sock_type: u32, protocol: u32) !std.posix.fd_t {
    const rc = std.c.socket(domain, sock_type, protocol);
    if (rc < 0) return error.SocketCreationFailed;
    return @intCast(rc);
}

/// Raw libc bind() wrapper. `posix.bind` was removed in Zig 0.16.
pub fn bind(fd: std.posix.fd_t, addr: *const std.posix.sockaddr, len: std.posix.socklen_t) !void {
    if (std.c.bind(fd, addr, len) < 0) return error.BindFailed;
}

/// Raw libc listen() wrapper. `posix.listen` was removed in Zig 0.16.
pub fn listen(fd: std.posix.fd_t, backlog: u31) !void {
    if (std.c.listen(fd, backlog) < 0) return error.ListenFailed;
}

/// Raw libc accept4() wrapper. `posix.accept` was removed in Zig 0.16.
pub fn accept4(listener_fd: std.posix.fd_t, flags: u32) !std.posix.fd_t {
    const rc = std.c.accept4(listener_fd, null, null, @intCast(flags));
    if (rc < 0) return error.AcceptFailed;
    return @intCast(rc);
}

/// Raw libc close() wrapper. `posix.close` was removed in Zig 0.16.
pub fn close(fd: std.posix.fd_t) void {
    _ = std.c.close(fd);
}

/// Linux epoll + eventfd + non-blocking socket shims for reactor loops (the TCP
/// server's `SubReactor`). Thin wrappers over the raw syscalls, with no policy of
/// their own, so a std API break is patched here instead of in each event loop.
/// Empty on other targets: callers gate on `builtin.target.os.tag == .linux`.
pub const reactor = if (builtin.target.os.tag == .linux) struct {
    const linux = std.os.linux;
    const posix = std.posix;

    pub const fd_t = posix.fd_t;
    pub const Event = linux.epoll_event;
    pub const IN: u32 = linux.EPOLL.IN;
    pub const OUT: u32 = linux.EPOLL.OUT;
    pub const ERR: u32 = linux.EPOLL.ERR;
    pub const HUP: u32 = linux.EPOLL.HUP;
    pub const RDHUP: u32 = linux.EPOLL.RDHUP;

    /// New close-on-exec epoll instance.
    pub fn epollCreate() !fd_t {
        const rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
        if (posix.errno(rc) != .SUCCESS) return error.EpollCreateFailed;
        return @intCast(rc);
    }

    /// New non-blocking, close-on-exec eventfd with a zero counter.
    pub fn eventFd() !fd_t {
        const rc = linux.eventfd(0, linux.EFD.NONBLOCK | linux.EFD.CLOEXEC);
        if (posix.errno(rc) != .SUCCESS) return error.EventFdCreateFailed;
        return @intCast(rc);
    }

    /// Register `fd` for `events`; `data` comes back in `Event.data.u64`.
    pub fn epollAdd(epoll_fd: fd_t, fd: fd_t, events: u32, data: u64) !void {
        var ev = Event{ .events = events, .data = .{ .u64 = data } };
        const rc = linux.epoll_ctl(epoll_fd, linux.EPOLL.CTL_ADD, fd, &ev);
        if (posix.errno(rc) != .SUCCESS) return error.EpollCtlFailed;
    }

    /// Replace the interest set and user data of an already registered `fd`.
    pub fn epollMod(epoll_fd: fd_t, fd: fd_t, events: u32, data: u64) !void {
        var ev = Event{ .events = events, .data = .{ .u64 = data } };
        const rc = linux.epoll_ctl(epoll_fd, linux.EPOLL.CTL_MOD, fd, &ev);
        if (posix.errno(rc) != .SUCCESS) return error.EpollCtlFailed;
    }

    /// Deregister `fd`. Best-effort: failures (e.g. not registered) are ignored.
    pub fn epollDel(epoll_fd: fd_t, fd: fd_t) void {
        _ = linux.epoll_ctl(epoll_fd, linux.EPOLL.CTL_DEL, fd, null);
    }

    /// Wait up to `timeout_ms` for readiness. Returns the filled prefix of `events`
    /// (empty on timeout), or null when the wait failed, EINTR included.
    pub fn epollWait(epoll_fd: fd_t, events: []Event, timeout_ms: i32) ?[]Event {
        const rc = linux.epoll_wait(epoll_fd, events.ptr, @intCast(events.len), timeout_ms);
        if (posix.errno(rc) != .SUCCESS) return null;
        return events[0..rc];
    }

    /// Add one to an eventfd counter, waking a waiter. Best-effort.
    pub fn eventFdSignal(fd: fd_t) void {
        var one: u64 = 1;
        _ = std.c.write(fd, @ptrCast(&one), @sizeOf(u64));
    }

    /// Reset a non-blocking eventfd counter to zero.
    pub fn eventFdDrain(fd: fd_t) void {
        var val: u64 = 0;
        while (true) {
            const rc = std.c.read(fd, @ptrCast(&val), @sizeOf(u64));
            if (rc <= 0) break;
        }
    }

    pub const SendResult = union(enum) {
        /// Bytes accepted by the kernel (always > 0).
        sent: usize,
        /// `send` returned 0.
        closed,
        /// `send` failed; `.AGAIN` means the socket buffer is full, `.INTR` retry.
        failed: posix.E,
    };

    /// One non-blocking `send(2)` with SIGPIPE suppressed. Never waits and never
    /// retries: the caller owns the EAGAIN / EINTR policy.
    pub fn sendNonBlocking(fd: fd_t, data: []const u8) SendResult {
        const rc = std.c.send(fd, data.ptr, data.len, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL);
        if (rc > 0) return .{ .sent = @intCast(rc) };
        if (rc == 0) return .closed;
        return .{ .failed = posix.errno(rc) };
    }

    pub const Readable = enum { data, eof, would_block, failed };

    /// Non-consuming, non-blocking probe of a socket's read side: is there request
    /// data, a clean EOF, nothing yet (EAGAIN / EINTR), or a socket error?
    pub fn peekReadable(fd: fd_t) Readable {
        var peek: [1]u8 = undefined;
        const rc = std.c.recv(fd, &peek, 1, linux.MSG.PEEK | linux.MSG.DONTWAIT);
        if (rc > 0) return .data;
        if (rc == 0) return .eof;
        return switch (posix.errno(rc)) {
            .AGAIN, .INTR => .would_block,
            else => .failed,
        };
    }
} else struct {};

/// Disable Nagle's algorithm (TCP_NODELAY) on a connected socket — critical
/// for low-latency request/response. Best-effort: failures are ignored.
///
/// Windows sockets created by Zig 0.17 `std.Io.net` are raw `\Device\Afd\Endpoint`
/// kernel handles, NOT Winsock `SOCKET`s (calling `ws2_32.setsockopt` fails silently
/// with `WSAENOTSOCK`, leaving Nagle enabled and causing 15.6ms delayed-ACK stalls).
/// Issue `IOCTL.AFD.SOCKOPT` directly via `std.Io.Operation.device_io_control`.
pub fn setNoDelay(handle: std.posix.fd_t) void {
    if (builtin.os.tag == .windows) {
        const win = std.os.windows;
        var one: u32 = 1;
        const info = win.AFD.SOCKOPT_INFO{
            .mode = .set,
            .level = win.ws2_32.IPPROTO.TCP,
            .optname = win.ws2_32.TCP.NODELAY,
            .optval = @ptrCast(&one),
            .optlen = @sizeOf(u32),
        };
        _ = io().operate(.{ .device_io_control = .{
            .file = .{ .handle = handle, .flags = .{ .nonblocking = true } },
            .code = win.IOCTL.AFD.SOCKOPT,
            .in = std.mem.asBytes(&info),
        } }) catch {};
    } else {
        std.posix.setsockopt(
            handle,
            std.posix.IPPROTO.TCP,
            std.posix.TCP.NODELAY,
            &std.mem.toBytes(@as(c_int, 1)),
        ) catch {};
    }
}

/// Read TCP_NODELAY state for a socket (used by tests to verify `setNoDelay`).
fn getNoDelay(handle: std.posix.fd_t) !bool {
    if (builtin.os.tag == .windows) {
        const win = std.os.windows;
        var val: u32 = 0;
        const info = win.AFD.SOCKOPT_INFO{
            .mode = .get,
            .level = win.ws2_32.IPPROTO.TCP,
            .optname = win.ws2_32.TCP.NODELAY,
            .optval = @ptrCast(&val),
            .optlen = @sizeOf(u32),
        };
        const res = try io().operate(.{ .device_io_control = .{
            .file = .{ .handle = handle, .flags = .{ .nonblocking = true } },
            .code = win.IOCTL.AFD.SOCKOPT,
            .in = std.mem.asBytes(&info),
            .out = std.mem.asBytes(&val),
        } });
        if (res.device_io_control.u.Status != .SUCCESS) return error.SocketOptionFailed;
        return val != 0;
    } else {
        var val: c_int = 0;
        var len: std.posix.socklen_t = @sizeOf(c_int);
        if (std.c.getsockopt(
            handle,
            std.posix.IPPROTO.TCP,
            std.posix.TCP.NODELAY,
            @ptrCast(&val),
            &len,
        ) != 0) return error.SocketOptionFailed;
        return val != 0;
    }
}

/// Bound socket send so slow/dead peers cannot block a writer forever.
/// Best-effort; failures are ignored.
///
/// Windows: `SO_SNDTIMEO` is a DWORD in milliseconds.
/// POSIX: `struct timeval`.
pub fn setSendTimeoutMs(handle: std.posix.fd_t, timeout_ms: u32) void {
    if (builtin.os.tag == .windows) {
        const setsockopt = @extern(
            *const fn (usize, c_int, c_int, [*]const u8, c_int) callconv(.c) c_int,
            .{ .name = "setsockopt", .library_name = "ws2_32" },
        );
        // winsock2.h
        const SOL_SOCKET: c_int = 0xffff;
        const SO_SNDTIMEO: c_int = 0x1005;
        var ms: u32 = timeout_ms;
        _ = setsockopt(@intFromPtr(handle), SOL_SOCKET, SO_SNDTIMEO, @ptrCast(&ms), @sizeOf(u32));
    } else {
        const sec: i64 = @intCast(timeout_ms / 1000);
        const usec: i64 = @as(i64, @intCast(timeout_ms % 1000)) * 1000;
        const timeval = std.posix.timeval{ .sec = @intCast(sec), .usec = @intCast(usec) };
        std.posix.setsockopt(
            handle,
            std.posix.SOL.SOCKET,
            std.posix.SO.SNDTIMEO,
            std.mem.asBytes(&timeval),
        ) catch {};
    }
}

/// Windows AFD write with lazy deadline computation: skips `nowNs()` completely
/// on the common synchronous `.SUCCESS` completion path, while still enforcing
/// `timeout_ms` across `.PENDING` waits and multi-chunk partial writes.
fn socketWindowsWriteWithTimeout(
    event_slot: *?std.os.windows.HANDLE,
    handle: std.posix.fd_t,
    buf: []const u8,
    timeout_ms: usize,
    deadline_opt: *?i128,
) !usize {
    const win = std.os.windows;
    if (deadline_opt.*) |d| {
        if (d <= nowNs()) return error.Timeout;
    }
    const event = event_slot.* orelse blk: {
        var ev: win.HANDLE = undefined;
        const event_all_access: win.ACCESS_MASK = @bitCast(@as(u32, 0x001f0003));
        if (win.ntdll.NtCreateEvent(&ev, event_all_access, null, .Notification, .FALSE) != .SUCCESS) return error.SystemResources;
        event_slot.* = ev;
        break :blk ev;
    };
    var iovec = win.AFD.WSABUF(.@"const"){ .len = @intCast(@min(buf.len, std.math.maxInt(u32))), .buf = buf.ptr };
    const request: win.AFD.SEND_INFO = .{
        .BufferArray = @ptrCast(&iovec),
        .BufferCount = 1,
        .AfdFlags = .{ .NO_FAST_IO = true, .OVERLAPPED = true },
        .TdiFlags = .{},
    };
    var iosb: win.IO_STATUS_BLOCK = undefined;
    const status = win.ntdll.NtDeviceIoControlFile(handle, event, null, null, &iosb, win.IOCTL.AFD.SEND, &request, @sizeOf(@TypeOf(request)), null, 0);
    switch (status) {
        .SUCCESS => {},
        .PENDING => {
            const d = deadline_opt.* orelse blk: {
                const computed = nowNs() + @as(i128, timeout_ms) * 1_000_000;
                deadline_opt.* = computed;
                break :blk computed;
            };
            const remaining = @max(d - nowNs(), 0);
            const timeout: i64 = -@as(i64, @intCast(@min(@divTrunc(remaining + 99, 100), std.math.maxInt(i64))));
            const waited = win.ntdll.NtWaitForSingleObject(event, .FALSE, &timeout);
            if (waited != .SUCCESS) {
                var cancel_iosb: win.IO_STATUS_BLOCK = undefined;
                _ = win.ntdll.NtCancelIoFileEx(handle, &iosb, &cancel_iosb);
                _ = win.ntdll.NtWaitForSingleObject(event, .FALSE, null);
                return if (waited == .TIMEOUT) error.Timeout else error.SocketIoFailed;
            }
        },
        else => return error.SocketIoFailed,
    }
    if (iosb.u.Status != .SUCCESS) return error.SocketIoFailed;
    return iosb.Information;
}

/// Windows sockets created by Zig use AFD directly and are not Winsock socket
/// objects. Submit the same AFD read/write as std.Io, but wait on a per-Stream
/// reusable event handle with a deadline. Always cancel AND drain a pending
/// request before its stack buffers or the destination can go out of scope.
fn socketWindowsBefore(comptime reading: bool, event_slot: *?std.os.windows.HANDLE, handle: std.posix.fd_t, buf: if (reading) []u8 else []const u8, deadline_ns: i128) !usize {
    const win = std.os.windows;
    if (deadline_ns <= nowNs()) return error.Timeout;
    const event = event_slot.* orelse blk: {
        var ev: win.HANDLE = undefined;
        const event_all_access: win.ACCESS_MASK = @bitCast(@as(u32, 0x001f0003));
        if (win.ntdll.NtCreateEvent(&ev, event_all_access, null, .Notification, .FALSE) != .SUCCESS) return error.SystemResources;
        event_slot.* = ev;
        break :blk ev;
    };
    var iovec = win.AFD.WSABUF(if (reading) .@"var" else .@"const"){ .len = @intCast(@min(buf.len, std.math.maxInt(u32))), .buf = buf.ptr };
    const request: if (reading) win.AFD.RECV_INFO else win.AFD.SEND_INFO = .{
        .BufferArray = @ptrCast(&iovec),
        .BufferCount = 1,
        .AfdFlags = .{ .NO_FAST_IO = true, .OVERLAPPED = true },
        .TdiFlags = if (reading) .{ .NORMAL = true } else .{},
    };
    var iosb: win.IO_STATUS_BLOCK = undefined;
    const status = win.ntdll.NtDeviceIoControlFile(handle, event, null, null, &iosb, if (reading) win.IOCTL.AFD.RECEIVE else win.IOCTL.AFD.SEND, &request, @sizeOf(@TypeOf(request)), null, 0);
    switch (status) {
        .SUCCESS => {},
        .PENDING => {
            const remaining = @max(deadline_ns - nowNs(), 0);
            const timeout: i64 = -@as(i64, @intCast(@min(@divTrunc(remaining + 99, 100), std.math.maxInt(i64))));
            const waited = win.ntdll.NtWaitForSingleObject(event, .FALSE, &timeout);
            if (waited != .SUCCESS) {
                var cancel_iosb: win.IO_STATUS_BLOCK = undefined;
                _ = win.ntdll.NtCancelIoFileEx(handle, &iosb, &cancel_iosb);
                _ = win.ntdll.NtWaitForSingleObject(event, .FALSE, null);
                return if (waited == .TIMEOUT) error.Timeout else error.SocketIoFailed;
            }
        },
        else => return error.SocketIoFailed,
    }
    if (iosb.u.Status != .SUCCESS) return error.SocketIoFailed;
    return iosb.Information;
}

/// POSIX readiness wait before a single-reader socket read. Never extend the
/// absolute deadline on EINTR or when the peer drips another byte.
/// Darwin ignores MSG_DONTWAIT when it sends on a stream socket and blocks instead, so a
/// write deadline only holds there if the descriptor itself is nonblocking.
const nonblocking_sends = builtin.os.tag.isDarwin();

/// A deadline for waits that have none.
const no_deadline_ns: i128 = std.math.maxInt(i64);

fn setNonblocking(handle: std.posix.fd_t) !void {
    const flags = std.c.fcntl(handle, std.posix.F.GETFL, @as(c_int, 0));
    if (flags < 0) return error.Unexpected;
    const nonblock: c_int = @bitCast(std.posix.O{ .NONBLOCK = true });
    if (std.c.fcntl(handle, std.posix.F.SETFL, flags | nonblock) < 0) return error.Unexpected;
}

fn clearNonblocking(handle: std.posix.fd_t) !void {
    const flags = std.c.fcntl(handle, std.posix.F.GETFL, @as(c_int, 0));
    if (flags < 0) return error.Unexpected;
    const nonblock: c_int = @bitCast(std.posix.O{ .NONBLOCK = true });
    if (std.c.fcntl(handle, std.posix.F.SETFL, flags & ~nonblock) < 0) return error.Unexpected;
}

const ConnectTimeoutError = error{
    ConnectionRefused,
    Timeout,
    NetworkUnreachable,
    HostUnreachable,
    AccessDenied,
    ConnectFailed,
};

fn mapConnectErrno(err: std.posix.E) ConnectTimeoutError {
    return switch (err) {
        .CONNREFUSED => error.ConnectionRefused,
        .TIMEDOUT => error.Timeout,
        .NETUNREACH => error.NetworkUnreachable,
        .HOSTUNREACH => error.HostUnreachable,
        .ACCES, .PERM => error.AccessDenied,
        else => error.ConnectFailed,
    };
}

fn waitReadable(handle: std.posix.fd_t, deadline_ns: i128) !void {
    while (true) {
        const remaining = deadline_ns - nowNs();
        if (remaining <= 0) return error.Timeout;
        const ms: c_int = @intCast(@min(@divTrunc(remaining + 999_999, 1_000_000), std.math.maxInt(c_int)));
        var pfd = std.posix.pollfd{ .fd = handle, .events = std.posix.POLL.IN, .revents = 0 };
        const rc = std.c.poll(@ptrCast(&pfd), 1, ms);
        if (rc < 0) {
            if (std.posix.errno(rc) == .INTR) continue;
            return error.SocketPollFailed;
        }
        if ((pfd.revents & std.posix.POLL.NVAL) != 0) return error.SocketPollFailed;
        if (rc > 0) return;
    }
}

/// POSIX readiness wait for socket writability bounded by an absolute deadline.
fn waitWritable(handle: std.posix.fd_t, deadline_ns: i128) !void {
    while (true) {
        const remaining = deadline_ns - nowNs();
        if (remaining <= 0) return error.Timeout;
        const ms: c_int = @intCast(@min(@divTrunc(remaining + 999_999, 1_000_000), std.math.maxInt(c_int)));
        var pfd = std.posix.pollfd{ .fd = handle, .events = std.posix.POLL.OUT, .revents = 0 };
        const rc = std.c.poll(@ptrCast(&pfd), 1, ms);
        if (rc < 0) {
            if (std.posix.errno(rc) == .INTR) continue;
            return error.SocketPollFailed;
        }
        if ((pfd.revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL)) != 0) {
            return error.BrokenPipe;
        }
        if (rc > 0) return;
    }
}

/// Best-effort peer IP of a connected socket via getpeername(2).
/// Returns null when the peer address is unavailable (getpeername failure or a
/// non-IP family) — callers must treat null as "cannot attribute this
/// connection to an IP", never as an error (#89: per-IP policies are enforced
/// only when the peer address is available on the accept path).
///
/// `std.posix.getpeername` is a hard `@compileError` on Windows, so the
/// Windows path calls Winsock's `getpeername` directly (same pattern as
/// `setNoDelay` above) and parses the raw sockaddr bytes.
pub fn getPeerAddress(handle: std.posix.fd_t) ?net.Address {
    if (builtin.os.tag == .windows) {
        const getpeername_fn = @extern(
            *const fn (usize, [*]u8, *c_int) callconv(.c) c_int,
            .{ .name = "getpeername", .library_name = "ws2_32" },
        );
        var buf: [128]u8 align(8) = undefined;
        var len: c_int = buf.len;
        if (getpeername_fn(@intFromPtr(handle), &buf, &len) != 0) return null;
        const family = std.mem.bytesToValue(u16, buf[0..2]);
        switch (family) {
            2 => { // AF_INET
                if (len < 8) return null;
                return .{ .inner = .{ .ip4 = .{
                    .bytes = buf[4..8].*,
                    .port = std.mem.readInt(u16, buf[2..4], .big),
                } } };
            },
            23 => { // AF_INET6
                if (len < 24) return null;
                return .{ .inner = .{ .ip6 = .{
                    .bytes = buf[8..24].*,
                    .port = std.mem.readInt(u16, buf[2..4], .big),
                } } };
            },
            else => return null,
        }
    } else {
        var storage_buf = std.mem.zeroes(std.posix.sockaddr.storage);
        var len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);
        std.posix.getpeername(handle, @ptrCast(&storage_buf), &len) catch return null;
        switch (storage_buf.family) {
            std.posix.AF.INET => {
                const sa: *const std.posix.sockaddr.in = @ptrCast(&storage_buf);
                return .{ .inner = .{ .ip4 = .{
                    .bytes = @bitCast(sa.addr),
                    .port = std.mem.bigToNative(u16, sa.port),
                } } };
            },
            std.posix.AF.INET6 => {
                const sa: *const std.posix.sockaddr.in6 = @ptrCast(&storage_buf);
                return .{ .inner = .{ .ip6 = .{
                    .bytes = sa.addr,
                    .port = std.mem.bigToNative(u16, sa.port),
                } } };
            },
            else => return null,
        }
    }
}

/// Networking compatibility layer.
/// Maps the old std.net.* API to the new std.Io.net.* API.
///
/// Excluded entirely on a narrow-atomics target: `std.Io.net` is socket code, and its lock
/// internals lower to `memory.atomic.wait32`, which wasm32 has no instruction for. Nothing in
/// the wasm entry root opens sockets — that is the whole point of the reduced root.
pub const net = if (wasm_target) struct {} else struct {
    const AfdEvent = if (builtin.os.tag == .windows) ?std.os.windows.HANDLE else void;
    const default_afd_event: AfdEvent = if (builtin.os.tag == .windows) null else {};

    /// Compatibility wrapper for std.net.Address → std.Io.net.IpAddress.
    pub const Address = struct {
        inner: std.Io.net.IpAddress,

        pub fn parseIp(addr: []const u8, port: u16) !Address {
            return .{ .inner = try std.Io.net.IpAddress.parse(addr, port) };
        }

        /// Create IPv4 address from 4 bytes and port.
        pub fn initIp4(bytes: [4]u8, port: u16) Address {
            return .{ .inner = .{ .ip4 = .{
                .bytes = bytes,
                .port = port,
            } } };
        }

        pub fn listen(self: Address, opts: struct {
            reuse_address: bool = true,
            /// Kernel accept queue depth. Join storms under multiplayer load
            /// need more than the Zig default (128) or clients see connect drops.
            kernel_backlog: u31 = 1024,
        }) !ServerCompat {
            const server = try std.Io.net.IpAddress.listen(&self.inner, io(), .{
                .reuse_address = opts.reuse_address,
                .kernel_backlog = opts.kernel_backlog,
            });
            return .{ .inner = server };
        }
    };

    /// Compatibility wrapper for std.net.Server.
    pub const ServerCompat = struct {
        inner: std.Io.net.Server,

        pub const Connection = struct {
            stream: Stream,
        };

        pub fn accept(self: *ServerCompat) !Connection {
            const stream = try self.inner.accept(io());
            return .{ .stream = .{ .inner = stream } };
        }

        /// The port the listener is bound to: the one the system chose when it was asked
        /// for port 0.
        pub fn getPort(self: *const ServerCompat) u16 {
            return self.inner.socket.address.getPort();
        }

        pub fn deinit(self: *ServerCompat) void {
            self.inner.deinit(io());
        }
    };

    /// Compatibility wrapper for std.net.Stream.
    /// Provides the old read/writeAll/close API over std.Io.net.Stream.
    pub const Stream = struct {
        inner: std.Io.net.Stream,
        read_timeout_ms: usize = 0,
        read_deadline_ns: ?i128 = null,
        /// Optional session deadline (e.g. accept-to-AUTH). Message boundaries
        /// cannot extend it. The owner clears it only after authentication.
        read_limit_ns: ?i128 = null,
        write_timeout_ms: usize = 0,
        afd_read_event: AfdEvent = default_afd_event,
        afd_write_event: AfdEvent = default_afd_event,
        /// The first write with a deadline sets this, on targets where only a nonblocking
        /// descriptor can honor one. Only writers use it; reads handle both modes.
        nonblocking: bool = false,

        pub fn beginRead(self: *Stream, timeout_ms: usize, allow_idle: bool) void {
            self.read_timeout_ms = timeout_ms;
            self.read_deadline_ns = if (allow_idle) null else nowNs() + @as(i128, timeout_ms) * 1_000_000;
        }

        pub fn read(self: *Stream, buf: []u8) !usize {
            if (buf.len == 0) return 0;
            var deadline = self.read_deadline_ns;
            if (self.read_limit_ns) |limit| deadline = if (deadline) |d| @min(d, limit) else limit;
            const handle = self.inner.socket.handle;
            const n = if (deadline) |d| blk: {
                if (builtin.os.tag == .windows) break :blk try socketWindowsBefore(true, &self.afd_read_event, handle, buf, d);
                try waitReadable(handle, d);
                break :blk try self.readAvailable(buf, d);
            } else try self.readAvailable(buf, no_deadline_ns);
            if (n > 0 and self.read_deadline_ns == null and self.read_timeout_ms > 0) {
                self.read_deadline_ns = nowNs() + @as(i128, self.read_timeout_ms) * 1_000_000;
            }
            return n;
        }

        fn readAvailable(self: *Stream, buf: []u8, deadline_ns: i128) !usize {
            const handle = self.inner.socket.handle;
            if (builtin.os.tag == .windows) {
                // Winsock SOCKETs are not CRT file descriptors, so the POSIX
                // read(2) path below is invalid on Windows. Route through the
                // Io net vtable (AFD receive under the hood).
                const zio = io();
                var iov = [_][]u8{buf};
                const res = try zio.operate(.{ .net_read = .{
                    .socket_handle = handle,
                    .data = &iov,
                } });
                return (try res.net_read).data_len;
            }
            // A wasm target has no sockets and std.posix is a hard compile error there, so this
            // is compiled out rather than left to fail. Reaching it means socket code ran on a
            // target without sockets.
            if (comptime narrow_atomics) return error.UnsupportedOnWasm;
            // POSIX: raw read(2) on the socket fd.
            while (true) {
                return std.posix.read(handle, buf) catch |err| {
                    if (comptime !nonblocking_sends) return err;
                    if (err != error.WouldBlock) return err;
                    // A writer made the descriptor nonblocking. Readers still wait for data.
                    try waitReadable(handle, deadline_ns);
                    continue;
                };
            }
        }

        pub fn writeAll(self: *Stream, data: []const u8) !void {
            const handle = self.inner.socket.handle;
            if (builtin.os.tag == .windows) {
                // AFD send; use a cancellable request when a deadline is set.
                // netWrite treats `data[data.len-1]` as the splat pattern, so
                // `data` must be non-empty: pass the payload as a one-element
                // vector with splat=1 and an empty header (an empty `data`
                // slice underflows `data.len - 1` inside the vtable).
                const zio = io();
                const empty_header: []const u8 = "";
                var deadline_opt: ?i128 = null;
                var written: usize = 0;
                while (written < data.len) {
                    const chunk = [_][]const u8{data[written..]};
                    const n = if (self.write_timeout_ms > 0)
                        try socketWindowsWriteWithTimeout(&self.afd_write_event, handle, data[written..], self.write_timeout_ms, &deadline_opt)
                    else
                        try (try zio.operate(.{ .net_write = .{
                            .socket_handle = handle,
                            .header = empty_header,
                            .data = &chunk,
                            .splat = 1,
                        } })).net_write;
                    if (n == 0) return error.BrokenPipe;
                    written += n;
                    // If a partial write occurred with a timeout configured, anchor the deadline
                    // now so remaining chunks are bounded by the total write budget.
                    if (written < data.len and self.write_timeout_ms > 0 and deadline_opt == null) {
                        deadline_opt = nowNs() + @as(i128, self.write_timeout_ms) * 1_000_000;
                    }
                }
                return;
            }
            const send_flags: u32 = std.posix.MSG.DONTWAIT | (if (builtin.os.tag == .linux) std.posix.MSG.NOSIGNAL else 0);
            if (comptime nonblocking_sends) {
                if (self.write_timeout_ms > 0 and !self.nonblocking) {
                    try setNonblocking(handle);
                    self.nonblocking = true;
                }
            }
            var deadline_opt: ?i128 = null;
            var written: usize = 0;
            while (written < data.len) {
                const rc = if (self.write_timeout_ms > 0)
                    std.c.send(handle, data[written..].ptr, data.len - written, send_flags)
                else
                    std.c.write(handle, data[written..].ptr, data.len - written);
                if (rc < 0) {
                    const errno = std.posix.errno(rc);
                    switch (errno) {
                        .INTR => continue,
                        .AGAIN => {
                            if (self.write_timeout_ms > 0) {
                                const d = deadline_opt orelse blk: {
                                    const fresh = nowNs() + @as(i128, self.write_timeout_ms) * 1_000_000;
                                    deadline_opt = fresh;
                                    break :blk fresh;
                                };
                                try waitWritable(handle, d);
                                continue;
                            }
                            if (self.nonblocking) {
                                try waitWritable(handle, no_deadline_ns);
                                continue;
                            }
                            return error.WouldBlock;
                        },
                        .PIPE => return error.BrokenPipe,
                        .CONNRESET => return error.ConnectionResetByPeer,
                        .BADF => return error.NotOpenForWriting,
                        else => return error.Unexpected,
                    }
                }
                const n: usize = @intCast(rc);
                if (n == 0) return error.BrokenPipe;
                written += n;
                if (written < data.len and self.write_timeout_ms > 0 and deadline_opt == null) {
                    deadline_opt = nowNs() + @as(i128, self.write_timeout_ms) * 1_000_000;
                }
            }
        }

        pub fn close(self: *Stream) void {
            if (builtin.os.tag == .windows) {
                if (self.afd_read_event) |ev| {
                    std.os.windows.CloseHandle(ev);
                    self.afd_read_event = null;
                }
                if (self.afd_write_event) |ev| {
                    std.os.windows.CloseHandle(ev);
                    self.afd_write_event = null;
                }
            }
            self.inner.close(io());
        }

        /// Shut both directions down WITHOUT releasing the handle, so a thread blocked
        /// in `read` wakes up (POSIX: poll reports HUP and read returns 0; Windows: the
        /// pending AFD receive is cancelled) and the owning thread can run its normal
        /// teardown. Unlike `close`, this is safe to call from another thread while the
        /// owner may still be using the stream — the handle stays valid until the owner
        /// closes it. Used by the publish path to evict stalled subscribers.
        pub fn shutdown(self: *Stream) void {
            if (comptime wasm_target) return;
            self.inner.shutdown(io(), .both) catch {};
            if (builtin.os.tag == .windows) {
                // shutdown() alone does not complete an in-flight AFD receive IRP:
                // cancel every pending I/O on the handle so the blocked reader returns.
                const cancel_io_ex = @extern(
                    *const fn (std.os.windows.HANDLE, ?*anyopaque) callconv(.winapi) std.os.windows.BOOL,
                    .{ .name = "CancelIoEx", .library_name = "kernel32" },
                );
                _ = cancel_io_ex(self.inner.socket.handle, null);
            }
        }

        /// Raw fd handle for setsockopt etc.
        pub fn getHandle(self: *const Stream) std.posix.fd_t {
            return self.inner.socket.handle;
        }
    };

    /// Connect to a remote TCP address (used by cluster node).
    pub fn tcpConnectToAddress(addr: Address) !Stream {
        const zio = io();
        const stream = try std.Io.net.IpAddress.connect(&addr.inner, zio, .{ .mode = .stream });
        return .{ .inner = stream };
    }

    /// Connect to a remote TCP address with a bounded connect timeout (ms).
    /// On POSIX, uses a non-blocking socket + poll(POLLOUT) + SO_ERROR check,
    /// then restores blocking mode so the returned Stream matches
    /// `tcpConnectToAddress`. On Windows, falls back to `tcpConnectToAddress`
    /// (clustering is Linux-only).
    pub fn tcpConnectToAddressTimeout(addr: Address, timeout_ms: u32) !Stream {
        if (comptime builtin.os.tag == .windows) {
            return tcpConnectToAddress(addr);
        }
        if (timeout_ms == 0) return error.Timeout;

        const deadline_ns = nowNs() + @as(i128, timeout_ms) * 1_000_000;

        var storage_buf = std.mem.zeroes(std.posix.sockaddr.storage);
        var addr_len: std.posix.socklen_t = undefined;
        var family: u32 = undefined;
        switch (addr.inner) {
            .ip4 => |ip4| {
                family = std.posix.AF.INET;
                const sa: *std.posix.sockaddr.in = @ptrCast(&storage_buf);
                sa.* = .{
                    .family = std.posix.AF.INET,
                    .port = std.mem.nativeToBig(u16, ip4.port),
                    .addr = @bitCast(ip4.bytes),
                };
                addr_len = @sizeOf(std.posix.sockaddr.in);
            },
            .ip6 => |ip6| {
                family = std.posix.AF.INET6;
                const sa: *std.posix.sockaddr.in6 = @ptrCast(&storage_buf);
                sa.* = .{
                    .family = std.posix.AF.INET6,
                    .port = std.mem.nativeToBig(u16, ip6.port),
                    .flowinfo = ip6.flow,
                    .addr = ip6.bytes,
                    .scope_id = ip6.interface.index,
                };
                addr_len = @sizeOf(std.posix.sockaddr.in6);
            },
        }

        const sock_type: u32 = if (comptime builtin.os.tag == .linux)
            std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC
        else
            std.posix.SOCK.STREAM;

        const fd = try socket(family, sock_type, std.posix.IPPROTO.TCP);
        errdefer close(fd);

        if (comptime builtin.os.tag != .linux) {
            try setNonblocking(fd);
            _ = std.c.fcntl(fd, std.posix.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC));
        }

        const rc = std.c.connect(fd, @ptrCast(&storage_buf), addr_len);
        if (rc < 0) {
            const err = std.posix.errno(rc);
            switch (err) {
                .INPROGRESS, .AGAIN, .INTR => {
                    while (true) {
                        const remaining = deadline_ns - nowNs();
                        if (remaining <= 0) return error.Timeout;
                        const ms: c_int = @intCast(@min(@divTrunc(remaining + 999_999, 1_000_000), std.math.maxInt(c_int)));
                        var pfd = std.posix.pollfd{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 };
                        const prc = std.c.poll(@ptrCast(&pfd), 1, ms);
                        if (prc < 0) {
                            if (std.posix.errno(prc) == .INTR) continue;
                            return error.ConnectFailed;
                        }
                        if (prc == 0) return error.Timeout;
                        if ((pfd.revents & std.posix.POLL.NVAL) != 0) return error.ConnectFailed;
                        var so_err: c_int = 0;
                        var so_err_len: std.posix.socklen_t = @sizeOf(c_int);
                        if (std.c.getsockopt(
                            fd,
                            std.posix.SOL.SOCKET,
                            std.posix.SO.ERROR,
                            @ptrCast(&so_err),
                            &so_err_len,
                        ) != 0) return error.ConnectFailed;
                        if (so_err != 0) {
                            if (so_err < 0) return error.ConnectFailed;
                            const mapped = intToEnum(std.posix.E, so_err) catch return error.ConnectFailed;
                            return mapConnectErrno(mapped);
                        }
                        break;
                    }
                },
                else => return mapConnectErrno(err),
            }
        }

        try clearNonblocking(fd);
        return .{ .inner = .{ .socket = .{ .handle = fd, .address = addr.inner } } };
    }
};

/// Stand-in for `cluster.Cluster` on a narrow-atomics target, where the cluster graph is
/// excluded from the build. A caller only ever holds an optional pointer plus a handful of
/// methods.
///
/// Every method REFUSES. None silently succeeds: a no-op `replicateWrite` would report a
/// successful replication that never happened, and a zeroed `identityPublicKey` would look
/// like a real identity. Reaching any of these means a cluster feature was invoked on a target
/// that has no clustering, and the caller is told so.
pub const ClusterStub = struct {
    /// Returns an error like every other method here. It used to `@panic`, which contradicted this
    /// block's own promise that every method REFUSES: a caller that handled
    /// `error.ClusterUnsupportedOnThisTarget` would still have been killed by a panic instead.
    pub fn identityPublicKey(_: *const ClusterStub) ![32]u8 {
        return error.ClusterUnsupportedOnThisTarget;
    }
    pub fn signWithIdentity(_: *const ClusterStub, _: []const u8) ![64]u8 {
        return error.ClusterUnsupportedOnThisTarget;
    }
    pub fn replicateWrite(_: *ClusterStub, _: []const u8, _: []const u8, _: bool) !void {
        return error.ClusterUnsupportedOnThisTarget;
    }
    pub fn replicateDelete(_: *ClusterStub, _: []const u8) !void {
        return error.ClusterUnsupportedOnThisTarget;
    }
    pub fn replicateVinsert(_: *ClusterStub, _: anytype) !void {
        return error.ClusterUnsupportedOnThisTarget;
    }
    pub fn replicateVbulkinsert(_: *ClusterStub, _: anytype) !void {
        return error.ClusterUnsupportedOnThisTarget;
    }
    pub fn replicateVdelete(_: *ClusterStub, _: []const u8, _: []const u8) !void {
        return error.ClusterUnsupportedOnThisTarget;
    }
    pub fn replicateVrabitqInstall(_: *ClusterStub, _: anytype) !void {
        return error.ClusterUnsupportedOnThisTarget;
    }
    pub fn requestCheckpointWitnesses(_: *ClusterStub, _: []const u8, _: []const u8) !usize {
        return error.ClusterUnsupportedOnThisTarget;
    }
};

test "Stream lazily creates, reuses, and closes deadline event handles" {
    if (comptime wasm_target) return error.SkipZigTest;
    const testing = std.testing;

    const listen_addr = try net.Address.parseIp("127.0.0.1", 0);
    var listener = try listen_addr.listen(.{ .reuse_address = true });
    defer listener.deinit();

    const bound_port = listener.inner.socket.address.getPort();

    const PeerCtx = struct {
        listener: *net.ServerCompat,
        fn run(ctx: @This()) void {
            var conn = ctx.listener.accept() catch return;
            defer conn.stream.close();
            conn.stream.beginRead(2_000, false);
            conn.stream.write_timeout_ms = 2_000;
            var buf: [4]u8 = undefined;
            _ = conn.stream.read(&buf) catch return;
            conn.stream.writeAll("pong") catch return;
            _ = conn.stream.read(&buf) catch return;
            conn.stream.writeAll("done") catch return;
        }
    };

    const thread = try std.Thread.spawn(.{}, PeerCtx.run, .{PeerCtx{ .listener = &listener }});
    defer thread.join();

    const connect_addr = net.Address.initIp4(.{ 127, 0, 0, 1 }, bound_port);
    var client = try net.tcpConnectToAddress(connect_addr);
    var closed = false;
    defer if (!closed) client.close();

    if (builtin.os.tag == .windows) {
        try testing.expect(client.afd_read_event == null);
        try testing.expect(client.afd_write_event == null);
    }

    client.beginRead(2_000, false);
    client.write_timeout_ms = 2_000;

    try client.writeAll("ping");
    var reply: [4]u8 = undefined;
    const n1 = try client.read(&reply);
    try testing.expectEqual(@as(usize, 4), n1);
    try testing.expectEqualStrings("pong", &reply);

    const first_read_ev = client.afd_read_event;
    const first_write_ev = client.afd_write_event;
    if (builtin.os.tag == .windows) {
        try testing.expect(first_read_ev != null);
        try testing.expect(first_write_ev != null);
    }

    // Second round-trip must reuse the same handles on Stream
    try client.writeAll("next");
    const n2 = try client.read(&reply);
    try testing.expectEqual(@as(usize, 4), n2);
    try testing.expectEqualStrings("done", &reply);

    if (builtin.os.tag == .windows) {
        try testing.expectEqual(first_read_ev, client.afd_read_event);
        try testing.expectEqual(first_write_ev, client.afd_write_event);
    }

    client.close();
    closed = true;

    if (builtin.os.tag == .windows) {
        try testing.expect(client.afd_read_event == null);
        try testing.expect(client.afd_write_event == null);
    }
}

test "Stream.shutdown from another thread wakes a blocked reader" {
    if (comptime wasm_target) return error.SkipZigTest;
    const testing = std.testing;

    const listen_addr = try net.Address.parseIp("127.0.0.1", 0);
    var listener = try listen_addr.listen(.{ .reuse_address = true });
    defer listener.deinit();
    const bound_port = listener.inner.socket.address.getPort();

    // A peer that connects and then stays silent until told to go away.
    const Peer = struct {
        port: u16,
        done: *std.atomic.Value(bool),
        fn run(p: @This()) void {
            var s = net.tcpConnectToAddress(net.Address.initIp4(.{ 127, 0, 0, 1 }, p.port)) catch return;
            defer s.close();
            while (!p.done.load(.acquire)) std.Thread.yield() catch {};
        }
    };
    var done = std.atomic.Value(bool).init(false);
    const peer = try std.Thread.spawn(.{}, Peer.run, .{Peer{ .port = bound_port, .done = &done }});
    defer peer.join();
    defer done.store(true, .release);

    var conn = try listener.accept();
    defer conn.stream.close();

    // Shut the accepted stream down from a third thread while the reader is parked.
    const Shutter = struct {
        stream: *net.Stream,
        fn run(sh: @This()) void {
            const t0 = nowNs();
            while (nowNs() - t0 < 150 * 1_000_000) std.Thread.yield() catch {};
            sh.stream.shutdown();
        }
    };
    const shutter = try std.Thread.spawn(.{}, Shutter.run, .{Shutter{ .stream = &conn.stream }});
    defer shutter.join();

    // Long deadline: if shutdown failed to wake the reader this would take 8 s and
    // fail the elapsed-time check below instead of hanging the suite.
    conn.stream.beginRead(8_000, false);
    const started = nowNs();
    var buf: [16]u8 = undefined;
    const result = conn.stream.read(&buf);
    const elapsed_ms = @divTrunc(nowNs() - started, 1_000_000);
    if (result) |n| try testing.expectEqual(@as(usize, 0), n) else |_| {}
    try testing.expect(elapsed_ms < 4_000);
}

test "setNoDelay actually enables TCP_NODELAY in the kernel" {
    if (comptime wasm_target) return error.SkipZigTest;
    const testing = std.testing;

    const listen_addr = try net.Address.parseIp("127.0.0.1", 0);
    var listener = try listen_addr.listen(.{ .reuse_address = true });
    defer listener.deinit();
    const bound_port = listener.inner.socket.address.getPort();

    const Client = struct {
        port: u16,
        fn run(c: @This()) void {
            var s = net.tcpConnectToAddress(net.Address.initIp4(.{ 127, 0, 0, 1 }, c.port)) catch return;
            defer s.close();
            setNoDelay(s.getHandle());
            var b: [1]u8 = undefined;
            _ = s.read(&b) catch {};
        }
    };
    const th = try std.Thread.spawn(.{}, Client.run, .{Client{ .port = bound_port }});
    defer th.join();

    var conn = try listener.accept();
    defer conn.stream.close();

    try testing.expect(!(try getNoDelay(conn.stream.getHandle())));
    setNoDelay(conn.stream.getHandle());
    try testing.expect(try getNoDelay(conn.stream.getHandle()));
}

test "tcpConnectToAddressTimeout connects on loopback and enforces zero/refused failures" {
    if (comptime wasm_target) return error.SkipZigTest;
    const testing = std.testing;

    const listen_addr = try net.Address.parseIp("127.0.0.1", 0);
    var listener = try listen_addr.listen(.{ .reuse_address = true });
    defer listener.deinit();
    const bound_port = listener.getPort();

    const connect_addr = net.Address.initIp4(.{ 127, 0, 0, 1 }, bound_port);

    // Zero timeout must fail immediately on POSIX.
    if (comptime builtin.os.tag != .windows) {
        try testing.expectError(error.Timeout, net.tcpConnectToAddressTimeout(connect_addr, 0));
    }

    const Peer = struct {
        listener: *net.ServerCompat,
        fn run(p: @This()) void {
            var conn = p.listener.accept() catch return;
            defer conn.stream.close();
            var buf: [4]u8 = undefined;
            _ = conn.stream.read(&buf) catch return;
            conn.stream.writeAll("ok!!") catch {};
        }
    };
    const th = try std.Thread.spawn(thread_start, Peer.run, .{Peer{ .listener = &listener }});
    defer th.join();

    var client = try net.tcpConnectToAddressTimeout(connect_addr, 1_000);
    defer client.close();
    try client.writeAll("ping");
    var reply: [4]u8 = undefined;
    const n = try client.read(&reply);
    try testing.expectEqual(@as(usize, 4), n);
    try testing.expectEqualStrings("ok!!", &reply);

    // Closed port should fail promptly with ConnectionRefused (or error) rather than hanging.
    // On Windows, tcpConnectToAddressTimeout falls back to blocking tcpConnectToAddress and
    // Winsock's loopback connect() retries SYN for ~2s before returning WSAECONNREFUSED.
    if (comptime builtin.os.tag != .windows) {
        var temp_listener = try (try net.Address.parseIp("127.0.0.1", 0)).listen(.{ .reuse_address = true });
        const closed_port = temp_listener.getPort();
        temp_listener.deinit();
        const t0 = nowNs();
        const closed_res = net.tcpConnectToAddressTimeout(net.Address.initIp4(.{ 127, 0, 0, 1 }, closed_port), 500);
        const elapsed_ms = @divTrunc(nowNs() - t0, 1_000_000);
        try testing.expect(closed_res == error.ConnectionRefused or closed_res == error.ConnectFailed or closed_res == error.Timeout);
        try testing.expect(elapsed_ms < 500);
    }
}

test "ShardedRwLock basic single-threaded lock and unlock" {
    var rw = ShardedRwLock{};
    rw.lockShared();
    rw.unlockShared();
    rw.lock();
    rw.unlock();
}

test "ShardedRwLock multi-threaded mutual exclusion under 8 readers + 2 writers" {
    if (comptime wasm_target or builtin.single_threaded) return error.SkipZigTest;
    const testing = std.testing;

    const Shared = struct {
        rw: ShardedRwLock = .{},
        // Two fields written under exclusive lock must ALWAYS satisfy b == a * 3 + 7
        // when observed under shared lock; a torn/racy read violates this invariant.
        a: u64 = 0,
        b: u64 = 7,
        active_writers: std.atomic.Value(u32) = .init(0),
        active_readers: std.atomic.Value(u32) = .init(0),
        violations: std.atomic.Value(u32) = .init(0),
        stop: std.atomic.Value(bool) = .init(false),
        reads_completed: std.atomic.Value(u32) = .init(0),
    };

    const Reader = struct {
        fn run(s: *Shared) void {
            var local_reads: u32 = 0;
            while (!s.stop.load(.acquire) or local_reads < 1_000) {
                s.rw.lockShared();
                _ = s.active_readers.fetchAdd(1, .acq_rel);
                if (s.active_writers.load(.acquire) != 0) {
                    _ = s.violations.fetchAdd(1, .monotonic);
                }
                const a = s.a;
                const b = s.b;
                if (b != a *% 3 +% 7) {
                    _ = s.violations.fetchAdd(1, .monotonic);
                }
                _ = s.active_readers.fetchSub(1, .acq_rel);
                s.rw.unlockShared();
                local_reads += 1;
                if (local_reads >= 20_000) break;
            }
            _ = s.reads_completed.fetchAdd(local_reads, .release);
        }
    };

    const Writer = struct {
        fn run(s: *Shared, iters: u32) void {
            for (0..iters) |_| {
                s.rw.lock();
                const prev_w = s.active_writers.fetchAdd(1, .acq_rel);
                if (prev_w != 0 or s.active_readers.load(.acquire) != 0) {
                    _ = s.violations.fetchAdd(1, .monotonic);
                }
                const next_a = s.a +% 1;
                s.a = next_a;
                // Deliberately separate the two writes to expose any missing exclusion.
                std.atomic.spinLoopHint();
                s.b = next_a *% 3 +% 7;
                _ = s.active_writers.fetchSub(1, .acq_rel);
                s.rw.unlock();
            }
        }
    };

    var shared = Shared{};
    const NUM_READERS = 8;
    const NUM_WRITERS = 2;
    const WRITER_ITERS: u32 = 500;

    var readers: [NUM_READERS]std.Thread = undefined;
    var writers: [NUM_WRITERS]std.Thread = undefined;

    for (&readers) |*th| {
        th.* = try std.Thread.spawn(.{}, Reader.run, .{&shared});
    }
    for (&writers) |*th| {
        th.* = try std.Thread.spawn(.{}, Writer.run, .{ &shared, WRITER_ITERS });
    }

    for (&writers) |*th| th.join();
    shared.stop.store(true, .release);
    for (&readers) |*th| th.join();

    try testing.expectEqual(@as(u32, 0), shared.violations.load(.acquire));
    try testing.expectEqual(@as(u64, NUM_WRITERS * WRITER_ITERS), shared.a);
    try testing.expectEqual(@as(u64, (NUM_WRITERS * WRITER_ITERS) * 3 + 7), shared.b);
    try testing.expect(shared.reads_completed.load(.acquire) >= NUM_READERS * 1_000);
}

test "thread_start leaves a stack to grow instead of committing all of it" {
    if (comptime builtin.os.tag != .windows or builtin.single_threaded or @sizeOf(usize) != 8) return error.SkipZigTest;

    const win = struct {
        /// MEMORY_BASIC_INFORMATION, 64-bit.
        const Region = extern struct {
            base: ?*anyopaque,
            allocation_base: ?*anyopaque,
            allocation_protect: u32,
            partition: u16,
            size: usize,
            state: u32,
            protect: u32,
            kind: u32,
        };
        extern "kernel32" fn VirtualQuery(address: ?*const anyopaque, region: *Region, len: usize) callconv(.winapi) usize;
        const RESERVED = 0x2000;
    };
    const Probe = struct {
        /// Bytes at the far end of the thread's stack that are set aside for
        /// it and not committed.
        waiting: usize = 0,
        sum: usize = 0,

        fn run(self: *@This()) void {
            var here: win.Region = undefined;
            if (win.VirtualQuery(&here, &here, @sizeOf(win.Region)) == 0) return;
            var first: win.Region = undefined;
            if (win.VirtualQuery(here.allocation_base, &first, @sizeOf(win.Region)) == 0) return;
            if (first.state == win.RESERVED) self.waiting = first.size;
            self.sum = descend(0, 1024);
        }

        /// More than 4 MiB of frames: far past what the thread started with.
        noinline fn descend(depth: usize, limit: usize) usize {
            var block: [4096]u8 = undefined;
            @memset(&block, @truncate(depth));
            std.mem.doNotOptimizeAway(&block);
            if (depth == limit) return block[0];
            const below = @call(.never_tail, descend, .{ depth + 1, limit });
            return below +% block[depth % block.len];
        }
    };

    var probe = Probe{};
    const thread = try std.Thread.spawn(thread_start, Probe.run, .{&probe});
    thread.join();
    // With Zig's default all 16 MiB of the stack are committed when the thread
    // starts, and nothing is left waiting.
    try std.testing.expect(probe.waiting >= 8 << 20);
    // What was left waiting was there to be used.
    try std.testing.expectEqual(@as(usize, 4 * (255 * 256 / 2)), probe.sum);
}
