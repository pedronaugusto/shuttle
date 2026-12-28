//! What the running code can ask of the stack it runs on, whichever that is:
//! a coroutine's, a context's, or the thread's own.
const builtin = @import("builtin");
const std = @import("std");
const Context = @import("Context.zig");
const memory = @import("memory.zig");
const Stack = @import("Stack.zig");
const coroutine = @import("coroutine.zig");
const teb = @import("teb.zig");
const thread_stack = @import("thread_stack.zig");
const trace = @import("trace.zig");

const is_windows = builtin.target.os.tag == .windows;

/// How many bytes the running code may still use of its stack before it
/// overflows: what a recursion asks before it goes deeper, to stop or to go
/// on elsewhere.
///
/// It is known in a coroutine, on every system. On a thread's own stack it
/// is known on Windows, Darwin, Linux and, in a program that links libc,
/// FreeBSD. In a context made with `Context.init` it is known on Windows;
/// elsewhere ask the stack it was made on (`Stack.remaining`), which a
/// context does not keep. Null where it is not known, and on a signal
/// handler's stack.
///
/// The first call on a thread asks the system, which on Linux reads a file;
/// after that it is a comparison. The main thread's stack on Linux is taken
/// to grow to the limit there was then (`ulimit -s`). On Windows what
/// `SetThreadStackGuarantee` keeps back is counted as usable.
pub noinline fn remaining() ?Stack.Bytes {
    const sp = trace.stackPointer();
    if (coroutine.current()) |c| return c.stack.remaining();
    if (is_windows) {
        const bounds = teb.get();
        return .fromRaw(sp -| lowestWindows(bounds.limit, bounds.deallocation, memory.pageSize()));
    }
    const own = thread_stack.own() orelse return null;
    return if (own.contains(sp)) .fromRaw(sp - own.low) else null;
}

/// The lowest byte a stack is used to before the system raises an overflow,
/// from its thread information block's bounds (`teb.Bounds`). The system
/// never commits the lowest page, and raises one when
/// the guard page reaches the page above. A stack committed down to its
/// lowest byte (`Stack.initBuffer`) has neither.
pub fn lowestWindows(limit: usize, deallocation: usize, page: usize) usize {
    if (limit <= deallocation) return limit;
    return @min(limit, deallocation + 2 * page);
}

/// The running code's return addresses, innermost first, into `out`, from the
/// call to this one: through the coroutine it runs in to the code that runs
/// that coroutine, and on, to the thread's first frame. A call on another
/// stack (`onStack`) is a coroutine here.
///
/// A coroutine's frames end at its first; the next address is where the code
/// that runs it goes on when it yields. That code's frames follow where its
/// stack is known, as `remaining` says for a thread's own; where it is not,
/// the trace ends at that address. The frames are followed by frame records,
/// and on Windows x64 by the system's unwinder. A program without frame
/// pointers, and code in no coroutine, gets what
/// `std.debug.captureCurrentStackTrace` finds: elsewhere than Windows that
/// follows a coroutine into its caller by the unwind tables.
///
/// Taking a trace needs little stack; printing one reads debug information,
/// on Windows with up to 1.5 MiB of stack. So take it in a coroutine and print
/// it from the thread's own stack.
pub noinline fn backtrace(out: []usize) []usize {
    return @call(.never_tail, backtraceFrom, .{ @returnAddress(), out });
}

/// As `backtrace`, from the frame that returns to `first_address`, or from the
/// innermost when none of the running stack's does.
pub noinline fn backtraceFrom(first_address: usize, out: []usize) []usize {
    const innermost = coroutine.current();
    if (innermost == null or !trace.suspended_available) {
        const from = std.debug.captureCurrentStackTrace(.{ .first_address = first_address }, out).return_addresses;
        if (from.len > 0) return out[0..from.len];
        // std's capture is empty when no frame returns to `first_address`.
        return out[0..std.debug.captureCurrentStackTrace(.{}, out).return_addresses.len];
    }
    var c = innermost.?;
    var n = trace.here(first_address, c.stack.bottom, c.stack.top, out).len;
    while (n < out.len) {
        const registers = &c.caller.registers;
        out[n] = registers.pc;
        n += 1;
        const outer = coroutine.outside(c);
        const bounds = boundsOf(&c.caller, outer) orelse break;
        n += trace.suspended(registers, bounds.low, bounds.high, null, out[n..]).len;
        c = outer orelse break;
    }
    return out[0..n];
}

/// The stack the code saved in `caller` is on: that of `outer`, the coroutine
/// it is in, or the thread's own. Null where it is not known.
fn boundsOf(caller: *const Context, outer: ?*const coroutine.Core) ?thread_stack.Bounds {
    if (outer) |o| return .{ .low = o.stack.bottom, .high = o.stack.top };
    if (is_windows) return .{ .low = caller.bounds.limit, .high = caller.bounds.base };
    const own = thread_stack.own() orelse return null;
    return if (own.contains(caller.stackPointer())) own else null;
}
