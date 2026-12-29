//! Where the running thread's own stack lies: what no switch knows, since a
//! thread's context is made of no stack of shuttle's.
//!
//! Each system is asked in its own way, once a thread, and the answer kept
//! for it: Darwin and FreeBSD (with libc) through pthread; Linux through
//! pthread for the threads libc made, and through `/proc/self/maps` for the
//! others and for the main thread, whose stack grows as it is used and which
//! musl measures only as far as it has grown. Windows keeps a thread's
//! bounds where a switch keeps a context's (`teb`), and is not asked here.
//! Elsewhere it is not known.
const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;

const os = builtin.target.os.tag;

/// Whether the running thread's stack can be asked for on this system. Where
/// it can the answer may still be that it is not known: Linux without `/proc`.
pub const known = switch (os) {
    .linux => true,
    .freebsd => builtin.link_libc,
    else => os.isDarwin(),
};

/// A thread's stack.
pub const Bounds = struct {
    /// The lowest byte it may grow to, above its guard.
    low: usize,
    /// One past its highest byte.
    high: usize,

    pub fn contains(b: Bounds, address: usize) bool {
        return address >= b.low and address < b.high;
    }
};

const Answer = union(enum) { unasked, unknown, known: Bounds };

/// The running thread's, once asked.
threadlocal var answer: Answer = .unasked;

/// The running thread's own stack, whatever stack the code asking runs on;
/// null where it is not known. Not inlined: a context may have changed
/// threads since its code last named a thread-local.
pub noinline fn own() ?Bounds {
    if (comptime !known) return null;
    const kept = &answer;
    switch (kept.*) {
        .unasked => {},
        .unknown => return null,
        .known => |bounds| return bounds,
    }
    const bounds = ask(@intFromPtr(kept)); // safe: an address, kept as a number
    kept.* = if (bounds) |b| .{ .known = b } else .unknown;
    return bounds;
}

/// `thread_local` is the address of a thread-local variable of this thread.
fn ask(thread_local: usize) ?Bounds {
    if (comptime os.isDarwin()) {
        const thread = std.c.pthread_self();
        const high = @intFromPtr(pthread_get_stackaddr_np(thread)); // safe: an address, kept as a number
        return .{ .low = high -| pthread_get_stacksize_np(thread), .high = high };
    }
    if (comptime os == .freebsd) return askPthread();
    const is_main = linux.getpid() == linux.gettid();
    if (builtin.link_libc and !is_main) return askPthread();
    if (is_main) {
        var limit: linux.rlimit = undefined;
        if (linux.errno(linux.getrlimit(.STACK, &limit)) != .SUCCESS) return null;
        const mapping = readMaps(.main_stack) orelse return null;
        return mapping.grown(std.math.cast(usize, limit.cur) orelse std.math.maxInt(usize), std.heap.pageSize());
    }
    // std lays a thread's guard, its stack and its thread-local storage in one
    // mapping, in that order, and takes access to the guard away.
    const mapping = readMaps(.{ .address = thread_local }) orelse return null;
    return .{ .low = mapping.low, .high = thread_local };
}

fn askPthread() ?Bounds {
    const c = std.c;
    var attr: c.pthread_attr_t = undefined;
    if (comptime os == .freebsd) {
        if (c.pthread_attr_init(&attr) != .SUCCESS) return null;
        if (pthread_attr_get_np(c.pthread_self(), &attr) != 0) {
            _ = c.pthread_attr_destroy(&attr);
            return null;
        }
    } else if (pthread_getattr_np(c.pthread_self(), &attr) != 0) return null;
    defer _ = c.pthread_attr_destroy(&attr);
    var low: ?*anyopaque = null;
    var size: usize = 0;
    if (pthread_attr_getstack(&attr, &low, &size) != 0) return null;
    const start = @intFromPtr(low orelse return null); // safe: an address, kept as a number
    return .{ .low = start, .high = start +| size };
}

// pthread.h of Darwin.
extern "c" fn pthread_get_stackaddr_np(thread: std.c.pthread_t) *anyopaque;
extern "c" fn pthread_get_stacksize_np(thread: std.c.pthread_t) usize;
// pthread.h of glibc and musl, and pthread_np.h of FreeBSD.
extern "c" fn pthread_getattr_np(thread: std.c.pthread_t, attr: *std.c.pthread_attr_t) c_int;
extern "c" fn pthread_attr_get_np(thread: std.c.pthread_t, attr: *std.c.pthread_attr_t) c_int;
extern "c" fn pthread_attr_getstack(attr: *const std.c.pthread_attr_t, low: *?*anyopaque, size: *usize) c_int;

/// Linux: the mapping `wanted`, or null where `/proc` cannot be read or has
/// none.
fn readMaps(wanted: Search.Wanted) ?Mapping {
    const rc = linux.open("/proc/self/maps", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(rc); // safe: a successful open returns a descriptor
    defer _ = linux.close(fd);
    var search: Search = .{ .wanted = wanted };
    var buffer: [512]u8 = undefined;
    while (search.found == null) {
        const n = linux.read(fd, &buffer, buffer.len);
        if (linux.errno(n) != .SUCCESS or n == 0) return null;
        search.feed(buffer[0..n]);
    }
    return search.found;
}

/// One line of `/proc/self/maps`.
pub const Mapping = struct {
    low: usize,
    high: usize,
    /// One past the mapping below it, or zero.
    below: usize,

    /// The main thread's stack when it has grown as far as the system lets
    /// it: to `limit` bytes (RLIMIT_STACK), and no nearer than 256 pages to
    /// the mapping below (the kernel's `stack_guard_gap`).
    pub fn grown(m: Mapping, limit: usize, page: usize) Bounds {
        const lowest = @max(m.high -| limit, m.below +| 256 *| page);
        return .{ .low = @min(m.low, lowest), .high = m.high };
    }
};

/// Finds a mapping in the text of `/proc/self/maps` (proc_pid_maps(5)), fed
/// to it in pieces of any length: a thread asking may have little stack left
/// to read the whole into.
pub const Search = struct {
    wanted: Wanted,
    found: ?Mapping = null,
    /// The line read now, and one past the mapping before it.
    low: usize = 0,
    high: usize = 0,
    below: usize = 0,
    field: enum { low, high, rest } = .low,
    /// The last bytes read of the line, which end in the mapping's name.
    tail: [main_stack.len]u8 = @splat(0),

    pub const Wanted = union(enum) {
        /// The mapping that holds an address.
        address: usize,
        /// The one the kernel names as the main thread's stack.
        main_stack,
    };

    const main_stack = "[stack]";

    pub fn feed(s: *Search, text: []const u8) void {
        for (text) |byte| {
            if (s.found != null) return;
            if (byte == '\n') s.endLine() else s.take(byte);
        }
    }

    fn take(s: *Search, byte: u8) void {
        switch (s.field) {
            .low => if (byte == '-') {
                s.field = .high;
            } else {
                s.low = withDigit(s.low, byte);
            },
            .high => if (byte == ' ') {
                s.field = .rest;
            } else {
                s.high = withDigit(s.high, byte);
            },
            .rest => {
                @memmove(s.tail[0 .. s.tail.len - 1], s.tail[1..]);
                s.tail[s.tail.len - 1] = byte;
            },
        }
    }

    fn endLine(s: *Search) void {
        const is_wanted = s.field == .rest and switch (s.wanted) {
            .address => |address| address >= s.low and address < s.high,
            .main_stack => std.mem.eql(u8, &s.tail, main_stack),
        };
        if (is_wanted) s.found = .{ .low = s.low, .high = s.high, .below = s.below };
        s.below = s.high;
        s.low = 0;
        s.high = 0;
        s.field = .low;
        s.tail = @splat(0);
    }

    /// `value` with a hexadecimal digit behind it. The kernel writes nothing
    /// else there; any other byte counts as zero.
    fn withDigit(value: usize, byte: u8) usize {
        // glint-ignore: Z026 -- a byte that is no digit makes an address nothing asks for
        const digit = std.fmt.charToDigit(byte, 16) catch 0;
        return (value << 4) | digit;
    }
};
