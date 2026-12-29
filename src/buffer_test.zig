//! Stacks in the caller's own memory: where they lie in it, that nothing
//! outside it is touched, and that contexts, coroutines and carving work on
//! them as on any other.
const builtin = @import("builtin");
const std = @import("std");
const Context = @import("Context.zig");
const Coroutine = @import("coroutine.zig").Coroutine;
const Stack = @import("Stack.zig");
/// Not on OpenBSD, which lets no stack pointer into memory that was not mapped
/// as a stack, as a test's own memory is not.
const supported = @import("arch.zig").supported and builtin.target.os.tag != .openbsd;

/// How far in from an unaligned start a buffer's stack may begin.
const edge = if (builtin.target.os.tag == .windows) std.heap.page_size_max else 16;
const room = 128 * 1024;

test "a buffer's stack lies inside it, aligned, and leaves every byte outside it alone" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const memory = try gpa.alloc(u8, room + 64);
    defer gpa.free(memory);
    for ([_]usize{ 0, 1, 7, 15, 16, 17 }) |offset| {
        @memset(memory, 0xa5);
        const buffer = memory[offset..][0..room];
        var stack = try Stack.initBuffer(buffer);
        const start = @intFromPtr(buffer.ptr);
        try std.testing.expect(stack.inBuffer());
        try std.testing.expect(stack.bottom >= start and stack.bottom < start + edge);
        try std.testing.expect(stack.end <= start + buffer.len and stack.end > start + buffer.len - 16);
        try std.testing.expectEqual(@as(usize, 0), stack.bottom % 16);
        try std.testing.expectEqual(@as(usize, 0), stack.top % 16);
        // No guard: no address is in one.
        try std.testing.expect(!stack.guards(stack.bottom - 1));

        const co = try Doubler.init(stack, double, .{});
        try std.testing.expectEqual(@as(u64, 6), co.next(3).yielded);
        try std.testing.expectEqual(@as(u64, 10), co.next(5).yielded);
        try std.testing.expectEqual(@as(u64, 7), co.next(0).returned);
        stack = co.deinit();
        try std.testing.expectEqual(stack.end, stack.top);
        // The pages of a buffer are its owner's: what was left there stays.
        const middle = stack.usable().len / 2;
        stack.usable()[middle] = 0x5a;
        stack.discard(stack.end);
        try std.testing.expectEqual(@as(u8, 0x5a), stack.usable()[middle]);
        stack.deinit();
        for (memory[0..offset]) |byte| try std.testing.expectEqual(@as(u8, 0xa5), byte);
        for (memory[offset + room ..]) |byte| try std.testing.expectEqual(@as(u8, 0xa5), byte);
    }
}

const Doubler = Coroutine(u32, u64, u64);

/// Yields twice what it is given, until it is given zero.
fn double(y: *Doubler.Yielder, first: u32) u64 {
    var n = first;
    while (n != 0) n = y.yield(2 * @as(u64, n)) catch |err| switch (err) {
        error.Canceled => return 0,
    };
    return 7;
}

test "a buffer too small for a stack, or for what is carved from it, is refused" {
    if (!supported) return error.SkipZigTest;
    var memory: [room]u8 align(16) = undefined;
    for ([_]usize{ 0, 1, 15, 31 }) |len| try std.testing.expectError(error.StackTooSmall, Stack.initBuffer(memory[0..len]));

    var stack = try Stack.initBuffer(&memory);
    defer stack.deinit();
    const all = stack.top - stack.bottom;
    try std.testing.expectError(error.StackTooSmall, stack.carveBytes(all + 1, .@"16"));
    // What is left is too small for a first frame.
    _ = try stack.carveBytes(all - 32, .@"16");
    try std.testing.expectError(error.StackTooSmall, Context.init(&stack, ?Context.Nothing, Context.Nothing, never, null));
    _ = try stack.carveBytes(32, .@"16");
    try std.testing.expectError(error.StackTooSmall, stack.carveBytes(1, .@"16"));
}

fn never(_: ?Context.Nothing, _: ?Context.Nothing) callconv(.c) noreturn {
    unreachable; // unreachable: no context is made with it
}

test "a stack that reserved its own memory is not a buffer's, whatever its guard" {
    if (!supported) return error.SkipZigTest;
    var stack = try Stack.init(.{ .size = .fromRaw(64 * 1024), .guard = .fromRaw(1) });
    defer stack.deinit();
    try std.testing.expect(!stack.inBuffer());
    try std.testing.expect(stack.guards(stack.bottom - 1));
}
