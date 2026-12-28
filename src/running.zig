//! What the running code can ask of the stack it runs on, whichever that is:
//! a coroutine's, a context's, or the thread's own.
const builtin = @import("builtin");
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
