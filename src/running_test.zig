//! What the running code is told of its stack, on a coroutine's, on a
//! context's, on a buffer's and on a thread's own.
const builtin = @import("builtin");
const std = @import("std");
const Context = @import("Context.zig");
const Coroutine = @import("coroutine.zig").Coroutine;
const Stack = @import("Stack.zig");
const running = @import("running.zig");
const supported = @import("arch.zig").supported;
const thread_stack = @import("thread_stack.zig");

const is_windows = builtin.target.os.tag == .windows;
/// Whether a thread's own stack is known here.
const thread_known = is_windows or thread_stack.known;
const page = 4096;

/// What is left once this call, and then `n` more with a page each, are on
/// the stack.
noinline fn deeper(n: usize) usize {
    var used: [page]u8 = undefined;
    std.mem.doNotOptimizeAway(&used);
    const left = if (n == 0) running.remaining().?.raw() else deeper(n - 1);
    std.mem.doNotOptimizeAway(&used);
    return left;
}

/// What is left falls by what is used, and by not much more.
fn expectFalls() !void {
    const before = running.remaining().?.raw();
    const after = deeper(3);
    try std.testing.expect(after <= before - 4 * page);
    try std.testing.expect(after >= before - 4 * page - 8 * 1024);
}

const Probe = Coroutine(void, void, anyerror!usize);

fn measure(_: *Probe.Yielder, _: void) anyerror!usize {
    try expectFalls();
    return running.remaining().?.raw();
}

test "in a coroutine, what is left is what lies between the stack pointer and the end of its stack" {
    if (!supported) return error.SkipZigTest;
    const size = 256 * 1024;
    const co = try Probe.init(try Stack.init(.{ .size = .fromRaw(size) }), measure, .{});
    const left = try co.next({}).returned;
    var stack = co.deinit();
    defer stack.deinit();
    // The coroutine's state and a few frames are above, and nothing else.
    try std.testing.expect(left < size and left > size - 32 * 1024);
}

test "in a coroutine on a buffer, what is left ends where the buffer does" {
    // OpenBSD lets no stack pointer into memory that was not mapped as a stack.
    if (!supported or builtin.target.os.tag == .openbsd) return error.SkipZigTest;
    const memory = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(memory);
    const co = try Probe.init(try Stack.initBuffer(memory), measure, .{});
    const left = try co.next({}).returned;
    var stack = co.deinit();
    defer stack.deinit();
    try std.testing.expect(left < memory.len and left > memory.len - 96 * 1024);
}

test "on a thread's own stack, what is left is within the size the thread was made with, and falls as it is used" {
    if (!thread_known or builtin.single_threaded) return error.SkipZigTest;
    const size = 1024 * 1024;
    const Thread = struct {
        fn run(result: *anyerror!usize) void {
            result.* = ask();
        }
        fn ask() anyerror!usize {
            try expectFalls();
            // Asked again: the same answer from what was kept.
            try expectFalls();
            return running.remaining().?.raw();
        }
    };
    var result: anyerror!usize = 0;
    const thread = try std.Thread.spawn(.{ .stack_size = size }, Thread.run, .{&result});
    thread.join();
    const left = try result;
    // A system may round the size up, and libc keep a thread's record in it. Windows commits the size, and reserves what
    // the program's header says where that is more.
    const most = if (is_windows) @max(size, std.Thread.SpawnConfig.default_stack_size) else size;
    // On Linux the thread's own storage lies in its stack, and ThreadSanitizer keeps 258 KiB there.
    const taken = if (builtin.sanitize_thread) 512 * 1024 else 256 * 1024;
    try std.testing.expect(left <= most + 128 * 1024 and left > size - taken);
}

test "on the main thread, what is left falls as it is used, and is asked of the thread's stack from a coroutine too" {
    if (!supported or !thread_known) return error.SkipZigTest;
    try expectFalls();
    const before = running.remaining().?.raw();
    const co = try Probe.init(try Stack.init(.{ .size = .fromRaw(64 * 1024) }), measure, .{});
    // The coroutine's own, not the thread's.
    try std.testing.expect(try co.next({}).returned < 64 * 1024);
    var stack = co.deinit();
    stack.deinit();
    const after = running.remaining().?.raw();
    try std.testing.expect(@max(before, after) - @min(before, after) < 4096);
}

test "in a context, the stack it was made on says what is left, and to code elsewhere that it does not run there" {
    if (!supported) return error.SkipZigTest;
    const Case = struct {
        var main_context: Context = .{};
        var context: Context = undefined;
        var stack: Stack = undefined;
        var left: ?usize = null;
        var asked: ?usize = null;
        fn run(_: ?Context.Nothing, _: ?Context.Nothing) callconv(.c) noreturn {
            left = if (stack.remaining()) |bytes| bytes.raw() else null;
            asked = if (running.remaining()) |bytes| bytes.raw() else null;
            _ = Context.switchTo(&context, &main_context, Context.Nothing, null);
            unreachable; // unreachable: the test ends the context without switching back
        }
    };
    const size = 128 * 1024;
    Case.stack = try Stack.init(.{ .size = .fromRaw(size) });
    defer Case.stack.deinit();
    try std.testing.expectEqual(null, Case.stack.remaining());
    Case.context = try Context.init(&Case.stack, ?Context.Nothing, Context.Nothing, Case.run, null);
    defer Case.context.deinit(&Case.stack);
    _ = Context.switchTo(&Case.main_context, &Case.context, Context.Nothing, null);
    try std.testing.expect(Case.left.? < size and Case.left.? > size - 32 * 1024);
    if (is_windows) {
        // The same end, by the thread information block.
        try std.testing.expect(@max(Case.left.?, Case.asked.?) - @min(Case.left.?, Case.asked.?) < 4096);
    } else {
        // Not known, rather than the thread's.
        try std.testing.expectEqual(null, Case.asked);
    }
}

test "Windows' bounds: a stack that grows ends a page above the lowest it commits, one that does not where it starts" {
    // Checked on every system: only numbers are read.
    try std.testing.expectEqual(@as(usize, 0x12000), running.lowestWindows(0x4d000, 0x10000, 0x1000));
    // Grown to its end already.
    try std.testing.expectEqual(@as(usize, 0x11000), running.lowestWindows(0x11000, 0x10000, 0x1000));
    // A buffer.
    try std.testing.expectEqual(@as(usize, 0x20000), running.lowestWindows(0x20000, 0x20000, 0x1000));
}
