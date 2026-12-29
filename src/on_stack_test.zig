//! `onStack`: that a function called on another stack is called as any other,
//! and that the stack comes back as it was.
const builtin = @import("builtin");
const std = @import("std");
const Coroutine = @import("coroutine.zig").Coroutine;
const Stack = @import("Stack.zig");
const onStack = @import("coroutine.zig").onStack;
const memory = @import("memory.zig");
const running = @import("running.zig");
const supported = @import("arch.zig").supported;
const trace = @import("trace.zig");

const is_windows = builtin.target.os.tag == .windows;

fn make() !Stack {
    return Stack.init(.{ .size = .fromRaw(128 * 1024) });
}

fn add(a: u32, b: []const u8, c: u64) u64 {
    return a + b.len + c;
}

/// Whether it runs on `stack`.
fn onIt(stack: *const Stack) bool {
    return stack.contains(trace.stackPointer());
}

fn count(n: *u32) void {
    n.* += 1;
}

fn half(n: u32) error{Odd}!u32 {
    return if (n % 2 == 0) n / 2 else error.Odd;
}

fn big(first: u64) [512]u64 {
    var out: [512]u64 = undefined;
    for (&out, first..) |*word, value| word.* = value;
    return out;
}

test "a function called on another stack is given its arguments and returns its value, or its error" {
    if (!supported) return error.SkipZigTest;
    var stack = try make();
    defer stack.deinit();
    const before = stack;
    try std.testing.expect(!onIt(&stack));
    try std.testing.expect(try onStack(&stack, onIt, .{&before}));
    try std.testing.expectEqual(@as(u64, 4 + 3 + 50), try onStack(&stack, add, .{ @as(u32, 4), "abc", @as(u64, 50) }));
    // Arguments known when compiling, and one of no size.
    try std.testing.expectEqual(@as(u64, 6), try onStack(&stack, add, .{ 1, "", 5 }));
    var n: u32 = 0;
    // The same stack each time, as it was.
    for (0..100) |_| try onStack(&stack, count, .{&n});
    try std.testing.expectEqual(@as(u32, 100), n);
    try std.testing.expectEqual(@as(u32, 21), try onStack(&stack, half, .{@as(u32, 42)}));
    try std.testing.expectError(error.Odd, onStack(&stack, half, .{@as(u32, 43)}));
    const words = try onStack(&stack, big, .{@as(u64, 7)});
    for (words, 7..) |word, value| try std.testing.expectEqual(@as(u64, value), word);
    try std.testing.expectEqual(before.top, stack.top);
    try std.testing.expectEqual(before.bottom, stack.bottom);
}

test "the errors of a call on another stack are the function's and the stack's" {
    const Result = @TypeOf(onStack(@as(*Stack, undefined), half, .{@as(u32, 1)}));
    try std.testing.expect(Result == (Stack.ReachError || error{Odd})!u32);
    try std.testing.expect(@TypeOf(onStack(@as(*Stack, undefined), count, .{@as(*u32, undefined)})) == Stack.ReachError!void);
}

test "a stack with no room for the call refuses it, runs nothing and stays as it was" {
    if (!supported) return error.SkipZigTest;
    var stack = try make();
    defer stack.deinit();
    const top = stack.top;
    // Windows keeps a guard page at the bottom of a stack, which nothing is carved from.
    const kept: usize = if (is_windows) memory.pageSize() else 0;
    _ = try stack.carveBytes(stack.top - stack.bottom - kept - 64, .@"16");
    const left = stack.top;
    var n: u32 = 0;
    try std.testing.expectError(error.StackTooSmall, onStack(&stack, count, .{&n}));
    try std.testing.expectEqual(@as(u32, 0), n);
    try std.testing.expectEqual(left, stack.top);
    stack.top = top;
    try onStack(&stack, count, .{&n});
    try std.testing.expectEqual(@as(u32, 1), n);
}

test "a call on another stack calls on a third, and what is left is each one's own" {
    if (!supported) return error.SkipZigTest;
    const Nest = struct {
        fn outer(third: *Stack) anyerror!usize {
            const before = running.remaining().?.raw();
            const inner = try onStack(third, left, .{});
            try std.testing.expectEqual(before, running.remaining().?.raw());
            return inner;
        }
        fn left() usize {
            return running.remaining().?.raw();
        }
    };
    var second = try make();
    defer second.deinit();
    var third = try Stack.init(.{ .size = .fromRaw(1024 * 1024) });
    defer third.deinit();
    const inner = try onStack(&second, Nest.outer, .{&third});
    try std.testing.expect(inner > 512 * 1024 and inner < 1024 * 1024);
}

const Counter = Coroutine(u32, u32, error{Canceled}!u32);

/// Yields from a stack other than the coroutine's.
fn yieldTwice(y: *Counter.Yielder, first: u32, defers: *u32) error{Canceled}!u32 {
    defer defers.* += 1;
    const second = try y.yield(first + 1);
    const third = try y.yield(second + 1);
    return third + 1;
}

fn yieldFar(y: *Counter.Yielder, first: u32, stack: *Stack, defers: *u32) error{Canceled}!u32 {
    defer defers.* += 1;
    return onStack(stack, yieldTwice, .{ y, first, defers }) catch |e| switch (e) {
        error.Canceled => return error.Canceled,
        error.StackTooSmall, error.SystemResources => unreachable, // unreachable: the stack is whole
    };
}

test "a coroutine yields from a call on another stack, and is canceled through it" {
    if (!supported) return error.SkipZigTest;
    var far = try make();
    defer far.deinit();
    const top = far.top;
    var defers: u32 = 0;
    {
        const co = try Counter.init(try make(), yieldFar, .{ &far, &defers });
        try std.testing.expectEqual(@as(u32, 11), co.next(10).yielded);
        try std.testing.expectEqual(@as(u32, 21), co.next(20).yielded);
        try std.testing.expectEqual(@as(u32, 31), try co.next(30).returned);
        var stack = co.deinit();
        stack.deinit();
    }
    try std.testing.expectEqual(@as(u32, 2), defers);
    try std.testing.expectEqual(top, far.top);
    {
        const co = try Counter.init(try make(), yieldFar, .{ &far, &defers });
        try std.testing.expectEqual(@as(u32, 11), co.next(10).yielded);
        var stack = co.deinit();
        stack.deinit();
    }
    // Both functions' defers ran, and the stack is free again.
    try std.testing.expectEqual(@as(u32, 4), defers);
    try std.testing.expectEqual(top, far.top);
}
