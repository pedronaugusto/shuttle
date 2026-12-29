//! Traces that go on from a coroutine into the code that runs it: shuttle's
//! own on every system, and std's by the unwind tables where they lead there.
const builtin = @import("builtin");
const std = @import("std");
const Coroutine = @import("coroutine.zig").Coroutine;
const Stack = @import("Stack.zig");
const onStack = @import("coroutine.zig").onStack;
const running = @import("running.zig");
const supported = @import("arch.zig").supported;
const thread_stack = @import("thread_stack.zig");
const trace = @import("trace.zig");

const is_windows = builtin.target.os.tag == .windows;
/// Whether a caller on the thread's own stack is walked here.
const thread_known = is_windows or thread_stack.known;

/// std's trace needs room for reading debug information, where it does.
fn make() !Stack {
    return Stack.init(.{ .size = .fromRaw(if (is_windows) 4 * 1024 * 1024 else 1024 * 1024) });
}

const Trace = struct {
    buffer: [96]usize = @splat(0),
    len: usize = 0,

    noinline fn take(t: *Trace) void {
        t.len = running.backtrace(&t.buffer).len;
    }
    noinline fn takeStd(t: *Trace) void {
        t.len = std.debug.captureCurrentStackTrace(.{}, &t.buffer).return_addresses.len;
    }
    fn all(t: *const Trace) []const usize {
        return t.buffer[0..t.len];
    }
};

const Taker = Coroutine(*Trace, void, void);

fn takeOnce(_: *Taker.Yielder, t: *Trace) void {
    t.take();
    std.mem.doNotOptimizeAway(t);
}

fn takeStdOnce(_: *Taker.Yielder, t: *Trace) void {
    t.takeStd();
    std.mem.doNotOptimizeAway(t);
}

/// Runs `co`, and takes a trace here too: the frames from this one's caller
/// outwards are in both.
noinline fn runAndTake(co: *Taker, inside: *Trace, here: *Trace) void {
    here.take();
    _ = co.next(inside);
    std.mem.doNotOptimizeAway(here);
}

noinline fn through(co: *Taker, inside: *Trace, here: *Trace) void {
    runAndTake(co, inside, here);
    std.mem.doNotOptimizeAway(co);
}

noinline fn throughTwo(co: *Taker, inside: *Trace, here: *Trace) void {
    through(co, inside, here);
    std.mem.doNotOptimizeAway(co);
}

test "a coroutine's trace goes on into the code that runs it, and through what called that" {
    // Its frames are compared with the thread's own as std finds them.
    if (!supported or builtin.omit_frame_pointer or builtin.strip_debug_info) return error.SkipZigTest;
    const co = try Taker.init(try make(), takeOnce, .{});
    var inside: Trace = .{};
    var here: Trace = .{};
    throughTwo(co, &inside, &here);
    const resumed_at = co.core.caller.registers.pc;
    var stack = co.deinit();
    defer stack.deinit();

    // take, takeOnce and the coroutine's entry at least are its own.
    const at = std.mem.findScalar(usize, inside.all(), resumed_at) orelse return error.EndsAtTheCoroutine;
    try std.testing.expect(at >= 2);
    if (!thread_known) return;
    // here: in take, in runAndTake, in through, in throughTwo, in this test.
    // Between where the code resumes and `through` lie the calls `next` makes,
    // where they are not inlined.
    try std.testing.expect(here.len >= 5);
    try std.testing.expect(std.mem.find(usize, inside.all()[at + 1 ..], here.buffer[2..5]) != null);
}

const Outer = Coroutine(void, void, anyerror!void);

/// Takes a trace here, and another in a coroutine it runs.
fn nested(_: *Outer.Yielder, _: void, here: *Trace, inside: *Trace) anyerror!void {
    here.take();
    const co = try Taker.init(try make(), takeOnce, .{});
    _ = co.next(inside);
    var stack = co.deinit();
    stack.deinit();
}

test "a trace goes on through every coroutine outwards" {
    if (!supported or !trace.suspended_available) return error.SkipZigTest;
    const co = try Outer.init(try make(), nested, .{ &nested_here, &nested_inside });
    try co.next({}).returned;
    const resumed_at = co.core.caller.registers.pc;
    var stack = co.deinit();
    defer stack.deinit();
    const here = nested_here.all();
    const inside = nested_inside.all();
    try std.testing.expect(std.mem.findScalar(usize, here, resumed_at) != null);
    // Past `take` and the call in `nested`, which differ, the frames are the same ones.
    try std.testing.expect(here.len > 3 and inside.len > here.len);
    try std.testing.expectEqualSlices(usize, here[2..], inside[inside.len - (here.len - 2) ..]);
}

var nested_here: Trace = .{};
var nested_inside: Trace = .{};

test "a trace of a call on another stack goes on into its caller" {
    if (!supported or !trace.suspended_available or !thread_known or builtin.strip_debug_info) return error.SkipZigTest;
    const Case = struct {
        noinline fn call(stack: *Stack, inside: *Trace, here: *Trace) !void {
            here.take();
            try onStack(stack, Trace.take, .{inside});
            std.mem.doNotOptimizeAway(here);
        }
    };
    var stack = try make();
    defer stack.deinit();
    var inside: Trace = .{};
    var here: Trace = .{};
    try Case.call(&stack, &inside, &here);
    try std.testing.expect(here.len >= 3);
    // The call in this test, from both.
    try std.testing.expect(std.mem.findScalar(usize, inside.all(), here.buffer[2]) != null);
}

/// A trace in a buffer of every length from none.
const Lengths = struct {
    var buffers: [97][96]usize = undefined;
    var lens: [97]usize = undefined;
};

fn takeShorter(_: *Outer.Yielder, _: void) anyerror!void {
    // One call site for them all: nothing in the loop tells one length from another.
    for (&Lengths.buffers, &Lengths.lens, 0..) |*buffer, *len, room| len.* = running.backtrace(buffer[0..room]).len;
}

test "a short buffer holds the innermost frames of the same trace" {
    if (!supported or !trace.suspended_available) return error.SkipZigTest;
    const co = try Outer.init(try make(), takeShorter, .{});
    try co.next({}).returned;
    var stack = co.deinit();
    defer stack.deinit();
    const whole = Lengths.buffers[96][0..Lengths.lens[96]];
    try std.testing.expect(whole.len > 2);
    for (&Lengths.buffers, Lengths.lens, 0..) |*buffer, len, room| try std.testing.expectEqualSlices(usize, whole[0..@min(room, whole.len)], buffer[0..len]);
}

test "code in no coroutine gets its own trace, from where it asks" {
    if (!supported or builtin.omit_frame_pointer) return error.SkipZigTest;
    var t: Trace = .{};
    t.take();
    // Whether std follows a thread's frames is its own to say.
    if (std.debug.captureCurrentStackTrace(.{}, &t.buffer).return_addresses.len > 0) try std.testing.expect(t.len > 0);
}

test "std's own trace goes on from a coroutine into the code that runs it, by the unwind tables" {
    // On Windows the system's unwinder ends with the coroutine's stack. The
    // other systems have the same tables, and are not required to be read.
    const follows = (builtin.target.os.tag == .linux and builtin.target.cpu.arch != .riscv64) or builtin.target.os.tag.isDarwin();
    if (!supported or !follows or builtin.strip_debug_info or builtin.unwind_tables == .none) return error.SkipZigTest;
    const co = try Taker.init(try make(), takeStdOnce, .{});
    var inside: Trace = .{};
    var here: Trace = .{};
    throughTwo(co, &inside, &here);
    const resumed_at = co.core.caller.registers.pc;
    var stack = co.deinit();
    defer stack.deinit();
    const at = std.mem.findScalar(usize, inside.all(), resumed_at) orelse return error.EndsAtTheCoroutine;
    try std.testing.expect(inside.len > at + 2);
}
