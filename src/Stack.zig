//! A stack a context runs on: reserved address space, a guard below it that
//! faults on any access, and on Windows pages committed as the stack grows.
//!
//! What a stack costs is the pages its code touches: the size is address
//! space, reserved no-access and then made usable. Elsewhere than Windows
//! the system commits a page on first touch.
//! On Windows the top pages are committed when the stack is made, with a
//! guard page below them; touching the guard commits the page below it,
//! as the system grows a thread's own stack, because a switch keeps the
//! thread information block's bounds on the running stack. The guard below
//! the stack is never committed: a fault there is a stack overflow.
//!
//! `initBuffer` makes one of the caller's own memory instead: nothing is
//! reserved and nothing guards it.
//!
//! A `Stack` is a value: copying it copies the description, not the
//! memory. Its memory is released by `deinit` when it was made by `init`,
//! or given back with `Pool.give` when a pool handed it out; a buffer stays
//! its owner's.
const Stack = @This();

const builtin = @import("builtin");
const std = @import("std");
const aegis = @import("aegis");
const memory = @import("memory.zig");
const native = @import("arch.zig").native;
const trace = @import("trace.zig");

pub const Bytes = aegis.units.Bytes(usize);

const is_windows = builtin.target.os.tag == .windows;

/// The lowest byte of the reservation: the guard starts here. `bottom` on a
/// stack in the caller's memory, which has no guard.
base: usize,
/// The lowest usable byte, just above the guard.
bottom: usize,
/// One past the highest usable byte, 16-aligned. `carve` lowers it.
top: usize,
/// One past the highest byte of the reservation: the top before anything
/// was carved from it.
end: usize,
/// Windows: the lowest committed byte. Elsewhere `bottom`.
limit: usize,
/// Valgrind's number for the stack, zero when not running under it.
valgrind: usize = 0,
/// Which pool slot the stack is, or none for a stack made by `init`.
slot: ?Slot = null,
/// Linux x86_64: the stack's shadow stack, made with it on a thread that
/// has one (`native.shadowFor`); none elsewhere.
shadow: native.Shadow = .{},

/// A pool's stack: its size class and its place there.
pub const Slot = struct { class: u16, index: u32 };

pub const Options = struct {
    /// Usable bytes, rounded up to whole pages.
    size: Bytes,
    /// Bytes of guard below the stack, rounded up to whole pages; one page
    /// when null. Zig emits no stack probes on aarch64, nor on x86_64 in
    /// ReleaseFast, so a frame larger than the guard can step over it: a
    /// stack whose code keeps large arrays in its frames wants a larger one.
    guard: ?Bytes = null,
    /// Windows: bytes committed at the top when the stack is made, rounded
    /// up to whole pages; two pages when null. The rest is committed as the
    /// stack grows.
    commit: ?Bytes = null,
};

pub const InitError = error{ SystemResources, Overflow };

/// A stack of its own reservation.
pub fn init(options: Options) InitError!Stack {
    const layout = try Layout.of(options);
    const reservation = try memory.reserve(layout.reserved);
    errdefer memory.release(reservation);
    const base = @intFromPtr(reservation.ptr); // safe: an address, kept as a number to lay the stack out
    var s: Stack = .{
        .base = base,
        .bottom = base + layout.guard,
        .top = base + layout.reserved,
        .end = base + layout.reserved,
        .limit = base + layout.guard,
    };
    try s.prepare(layout.commit, .reserved);
    s.shadow = try native.shadowFor(layout.usable);
    s.register();
    return s;
}

/// A stack in `buffer`, memory of the caller's: a static array, part of an
/// arena, a mapping made some other way. Its ends are rounded inwards to 16
/// bytes, and on Windows its start to a page. The buffer is the stack's
/// until `deinit`, which leaves it to the caller.
///
/// **Nothing guards it.** Code that runs off its end writes over whatever
/// lies below the buffer, and nothing notices: not the switch, not the
/// system, not the segfault handler. So a buffer is for code whose depth is
/// known. A caller that maps the memory itself can keep a page below the
/// buffer that faults on any access; the handler then names the overflow
/// (`overflow.handleSegfault`), as one beside the stack pointer.
///
/// The memory must be readable and writable whole (on Windows committed:
/// the system grows no buffer), and on OpenBSD mapped as a stack, which it
/// asks of any memory a stack pointer points into.
pub fn initBuffer(buffer: []u8) ReachError!Stack {
    const edge = if (is_windows) memory.pageSize() else 16;
    if (buffer.len < 2 * edge) return error.StackTooSmall;
    const start = @intFromPtr(buffer.ptr); // safe: an address, kept as a number to lay the stack out
    const bottom = std.mem.alignForward(usize, start, edge);
    const top = std.mem.alignBackward(usize, start + buffer.len, 16);
    var s: Stack = .{ .base = bottom, .bottom = bottom, .top = top, .end = top, .limit = bottom };
    s.shadow = try native.shadowFor(top - bottom);
    s.register();
    return s;
}

/// Whether the stack is the caller's memory: every other has a guard.
pub fn inBuffer(s: *const Stack) bool {
    return s.base == s.bottom;
}

/// Releases a stack made by `init`, and lets go of a buffer. Nothing may
/// run on it.
pub fn deinit(s: *Stack) void {
    aegis.assert.invariant(s.slot == null, "s.slot == null"); // a pool's stack goes back with Pool.give
    s.unregister();
    native.releaseShadow(s.shadow, s.end - s.bottom);
    if (!s.inBuffer()) memory.release(memory.pages(s.base, s.end));
    s.* = undefined;
}

/// What `Options` ask for, in whole pages.
pub const Layout = struct {
    guard: usize,
    usable: usize,
    commit: usize,
    /// The guard and the usable bytes.
    reserved: usize,

    pub fn of(options: Options) error{Overflow}!Layout {
        const page = memory.pageSize();
        // Windows keeps a guard page inside the usable bytes, below what is committed.
        const least = if (is_windows) 2 * page else page;
        const usable_bytes = @max(try roundPages(options.size, page), least);
        const guard_bytes = @max(try roundPages(options.guard orelse .fromRaw(page), page), page);
        const commit = @min(usable_bytes - page, try roundPages(options.commit orelse .fromRaw(2 * page), page));
        const reserved = (Bytes.fromRaw(usable_bytes).add(.fromRaw(guard_bytes)) catch return error.Overflow).raw();
        return .{ .guard = guard_bytes, .usable = usable_bytes, .commit = @max(commit, page), .reserved = reserved };
    }
};

fn roundPages(bytes: Bytes, page: usize) error{Overflow}!usize {
    const up = (aegis.int.Checked(usize).init(bytes.raw()).add(page - 1) catch return error.Overflow).raw();
    return std.mem.alignBackward(usize, up, page);
}

/// What faults below a stack's usable bytes.
pub const Guard = enum {
    /// The reservation's own no-access pages, left as they are: a mapping
    /// of their own, between the stack and whatever lies below.
    reserved,
    /// Linux 6.13 and later: a guard region in committed memory, so that
    /// stacks laid side by side make one mapping (`vm.max_map_count`).
    region,
};

/// Makes a stack in reserved address space usable, with its guard below
/// it. When it fails nothing may run on the stack, and trying again is
/// harmless. Windows: commits the top `commit` bytes and a guard page below
/// them, the guard below the stack staying reserved. Elsewhere: makes the
/// usable bytes readable and writable, committed as they are touched.
pub fn prepare(s: *Stack, commit: usize, guard: Guard) error{SystemResources}!void {
    if (!is_windows) {
        switch (guard) {
            .reserved => try memory.commit(memory.pages(s.bottom, s.end), false),
            .region => {
                try memory.commit(memory.pages(s.base, s.end), false);
                try memory.installGuard(memory.pages(s.base, s.bottom));
            },
        }
        s.limit = s.bottom;
        return;
    }
    aegis.assert.invariant(guard == .reserved, "guard == .reserved");
    const page = memory.pageSize();
    const low = s.end - commit;
    aegis.assert.invariant(low - page >= s.bottom, "low - page >= s.bottom");
    try memory.commit(memory.pages(low, s.end), false);
    try memory.commit(memory.pages(low - page, low), true);
    s.limit = low;
}

pub const ReachError = error{
    /// The stack has not the bytes asked for: a larger one may.
    StackTooSmall,
    /// Windows: the system refused to commit them. The stack is as it was
    /// and may be used, or asked again. From `initBuffer` on Linux: it
    /// refused the shadow stack a thread that has one needs.
    SystemResources,
};

/// Makes the stack usable down to `low` before code other than its own
/// writes there: on Windows the system grows a stack only for the thread
/// running on it, so a context's first frame and anything carved above it,
/// written by the thread making the context, are committed here.
pub fn reach(s: *Stack, low: usize) ReachError!void {
    if (low < s.bottom) return error.StackTooSmall;
    if (!is_windows or s.inBuffer()) return;
    const page = memory.pageSize();
    const want = std.mem.alignBackward(usize, low, page);
    if (want >= s.limit) return;
    if (want - page < s.bottom) return error.StackTooSmall;
    try s.grow(want, memory.commit);
}

/// Windows: moves the committed top down to `want`, a page boundary below
/// `limit` with a page of the stack left below it, through `commit`
/// (`memory.commit`). The new guard page is made first, and the old one goes
/// only in the commit that makes everything above the new one usable: a
/// refusal of either leaves the page below `limit` a guard page, which the
/// stack grows through.
fn grow(s: *Stack, want: usize, comptime commit: fn (range: memory.Pages, as_guard: bool) memory.Error!void) memory.Error!void {
    try commit(memory.pages(want - memory.pageSize(), want), true);
    try commit(memory.pages(want, s.limit), false);
    s.limit = want;
}

/// Takes a `T` from the top of the stack, for what lives as long as the
/// code on it: a coroutine's state and its arguments. The stack below is
/// what is left to run on.
pub fn carve(s: *Stack, comptime T: type) ReachError!*T {
    const bytes = try s.carveBytes(@sizeOf(T), .of(T));
    return @ptrCast(@alignCast(bytes));
}

/// Takes `len` bytes aligned to `alignment` from the top of the stack: what
/// `carve` does for a size and an alignment known only at run time, as a
/// runtime's task context and result are. The alignment is at least 16, the
/// stack's own, so the stack below stays aligned for a call.
pub fn carveBytes(s: *Stack, len: usize, alignment: std.mem.Alignment) ReachError![*]u8 {
    if (len > s.top - s.bottom) return error.StackTooSmall;
    const at = std.mem.alignBackward(usize, s.top - len, @max(alignment.toByteUnits(), 16));
    if (at < s.bottom) return error.StackTooSmall;
    try s.reach(at);
    s.top = at;
    return @ptrFromInt(at);
}

/// The usable bytes, what has been carved included.
pub fn size(s: *const Stack) Bytes {
    return .fromRaw(s.end - s.bottom);
}

/// The usable bytes themselves, `bottom` to `end`, for code that reads or
/// fills a stack nothing runs on (a scheduler measuring how deep its tasks
/// went). On Windows only the bytes from `limit` up are committed: `reach`
/// the lowest byte touched first.
pub fn usable(s: *const Stack) []u8 {
    const low: [*]u8 = @ptrFromInt(s.bottom);
    return low[0 .. s.end - s.bottom];
}

/// Whether `address` lies in the stack's usable bytes.
pub fn contains(s: *const Stack, address: usize) bool {
    return address >= s.bottom and address < s.end;
}

/// Whether `address` lies in the guard below the stack: an access there is
/// a stack overflow. Never of a buffer's stack, which has none.
pub fn guards(s: *const Stack, address: usize) bool {
    return address >= s.base and address < s.bottom;
}

/// How many bytes the running code may still use of the stack before it
/// overflows; null when it does not run on it. For code on a context made
/// with `Context.init`: a coroutine, and a thread, ask `shuttle.remaining`.
pub noinline fn remaining(s: *const Stack) ?Bytes {
    const sp = trace.stackPointer();
    if (!s.contains(sp)) return null;
    // Windows raises an overflow when the lowest page is touched.
    const lowest = if (is_windows and !s.inBuffer()) s.bottom + memory.pageSize() else s.bottom;
    return .fromRaw(sp -| lowest);
}

/// Gives the pages of the stack below `keep_from` back to the system: a
/// stack that once ran deep stops holding the memory. Nothing may run on
/// the stack below `keep_from`. Not on Windows, whose stacks grow only
/// through their guard page, nor for a buffer, whose pages are its owner's.
pub fn discard(s: *const Stack, keep_from: usize) void {
    if (s.inBuffer()) return;
    const high = std.mem.alignBackward(usize, @min(keep_from, s.end), memory.pageSize());
    if (high <= s.bottom) return;
    // Pages the system did not take stay usable: the stack is as it was.
    _ = memory.discard(memory.pages(s.bottom, high));
}

/// Tells Valgrind the stack is one, so that a switch onto it is not taken
/// for an enormous frame.
pub fn register(s: *Stack) void {
    s.valgrind = std.valgrind.stackRegister(s.usable());
}

pub fn unregister(s: *Stack) void {
    if (s.valgrind != 0) std.valgrind.stackDeregister(s.valgrind);
    s.valgrind = 0;
}

test "a stack the system refuses to commit more of keeps the guard page it grows through" {
    if (!@import("arch.zig").supported) return error.SkipZigTest;
    // Windows' growth over eight pages that are only counted, so it is checked on every system.
    const Fake = struct {
        const State = enum { reserved, guard, usable };
        var states: [8]State = undefined;
        var base: usize = 0;
        var calls: usize = 0;
        /// Which call the system refuses, counted from one; none when zero.
        var refused: usize = 0;

        fn commit(range: memory.Pages, as_guard: bool) memory.Error!void {
            calls += 1;
            if (calls == refused) return error.SystemResources;
            const first = (@intFromPtr(range.ptr) - base) / memory.pageSize();
            @memset(states[first..][0 .. range.len / memory.pageSize()], if (as_guard) .guard else .usable);
        }
    };
    const page = memory.pageSize();
    Fake.base = 64 * page; // an address no byte of which is touched
    for (0..3) |refused| {
        // The guard below the stack, then two pages committed at the top and a guard page below them.
        Fake.states = .{ .reserved, .reserved, .reserved, .reserved, .reserved, .guard, .usable, .usable };
        Fake.calls = 0;
        Fake.refused = refused;
        var s: Stack = .{ .base = Fake.base, .bottom = Fake.base + page, .top = Fake.base + 8 * page, .end = Fake.base + 8 * page, .limit = Fake.base + 6 * page };
        const want = Fake.base + 3 * page;
        if (refused == 0) {
            try s.grow(want, Fake.commit);
            try std.testing.expectEqual(want, s.limit);
        } else {
            try std.testing.expectError(error.SystemResources, s.grow(want, Fake.commit));
            try std.testing.expectEqual(Fake.base + 6 * page, s.limit);
        }
        const committed = (s.limit - Fake.base) / page;
        try std.testing.expectEqual(Fake.State.guard, Fake.states[committed - 1]);
        for (Fake.states[committed..]) |state| try std.testing.expectEqual(Fake.State.usable, state);
        try std.testing.expectEqual(Fake.State.reserved, Fake.states[0]);
    }
}
