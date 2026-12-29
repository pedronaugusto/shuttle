//! A context: code with a stack of its own, which runs until it switches to
//! another context and continues where it stopped when one switches back.
//!
//! A thread's own context is `.{}`: it needs no stack and no `init`, and is
//! saved when the thread first switches away. A context made with `init`
//! starts at its entry when first switched to. A context is what a switch
//! saves and nothing more: the stack it runs on is its maker's to keep, and
//! the calls that need the stack (`init`, `deinit`, `trace`) are given it.
//!
//! A switch is a call as far as the code on either side can tell: the
//! registers the calling convention says a call keeps are kept, the
//! floating-point control state included, and the others are not.
//! Switching is symmetric: any context may switch to any suspended one, on
//! any thread. What a context may do when it moves between threads is in
//! `docs/design.md`.
const Context = @This();

const builtin = @import("builtin");
const std = @import("std");
const memory = @import("memory.zig");
const native = @import("arch.zig").native;
const Stack = @import("Stack.zig");
const sanitizer = @import("sanitizer.zig");
const teb = @import("teb.zig");
const trace_ = @import("trace.zig");

const is_windows = builtin.target.os.tag == .windows;

/// Saved while the context is suspended. Zero before that, the padding no
/// switch writes included: a switch compares it with the control state.
registers: native.Registers = std.mem.zeroes(native.Registers),
/// Windows: the thread information block's stack fields, saved while the
/// context is suspended; the switch's assembly exchanges them.
bounds: if (is_windows) teb.Bounds else void = if (is_windows) undefined else {},
/// ThreadSanitizer's record of the context.
fiber: sanitizer.Fiber = sanitizer.none,
/// What the context's code runs inside (the context of the coroutine whose
/// code it is), saved while the context is suspended. A switch saves the
/// thread's into the context it leaves and installs the one it resumes, so
/// it moves with the context to whichever thread resumes it. A coroutine's
/// own context names itself; `.{}` and `init` name nothing.
inside: ?*Context = null,
/// The message type every switch to the context carries (`kindOf`): named
/// by `init`, or by the first switch from a thread's own context, and
/// checked by every switch after.
carries: ?*const Kind = null,

/// A message type, as a context records the one its switches carry: one
/// address per type, holding its name for the panic that refuses another.
pub const Kind = struct { name: []const u8 };

/// The `Kind` of `Message`, the same address wherever it is asked for.
pub fn kindOf(comptime Message: type) *const Kind {
    return &struct {
        const kind: Kind = .{ .name = @typeName(Message) };
    }.kind;
}

/// Whether `c` carries `kind`, recording it on a context that has not
/// carried any yet.
pub fn carriesKind(c: *Context, kind: *const Kind) bool {
    const known = c.carries orelse {
        c.carries = kind;
        return true;
    };
    return known == kind;
}

/// What the code running on this thread runs inside: the `inside` of its
/// context, installed by the switch that resumed it.
threadlocal var running_inside: ?*Context = null;

/// This thread's slot, its address taken afresh at every call. The compiler
/// may otherwise reuse a thread-local's address computed before a switch
/// after it, the address of the thread a moved context left: on aarch64 the
/// address is a register read it merges freely (reactor's lanes crashed so
/// in optimized builds). The address passes through an assembly statement,
/// which the compiler cannot see through.
noinline fn insideSlot() *?*Context {
    // glint-ignore: P007 -- boundary: the slot's address passes through the processor unchanged, so the compiler cannot reuse one from before a switch
    return asm volatile (""
        : [address] "=r" (-> *?*Context),
        : [slot] "0" (&running_inside),
    );
}

/// What the running code runs inside, as `inside` names it: null outside
/// any coroutine.
pub fn runningInside() ?*Context {
    return insideSlot().*;
}

/// The message type of contexts whose switches carry none: its only value
/// is null.
pub const Nothing = *opaque {};

/// The first function of a context whose code is handed an `Arg` and whose
/// switches carry `Message`s: `arg` is what `init` was given, `message`
/// what the first switch to it sent. `Arg` is a pointer, or an optional
/// one; `Message` a pointer to what the switches share (`Nothing` when
/// they share nothing). It never returns: when its work is done it
/// switches away for good, and whoever holds the context releases it.
pub fn Entry(comptime Arg: type, comptime Message: type) type {
    comptime checkArg(Arg);
    comptime checkMessage(Message);
    return *const fn (arg: Arg, message: ?Message) callconv(.c) noreturn;
}

/// What the first argument register holds: an address, never a slice.
fn checkArg(comptime Arg: type) void {
    if (argRefusal(Arg)) |why| @compileError(why);
}

/// Why `Arg` cannot be a context's argument, or null when it can: it is one
/// address, in the first argument register of a C call. A function's
/// address goes there only under the C calling convention, the one a C
/// parameter may name.
pub fn argRefusal(comptime Arg: type) ?[]const u8 {
    const pointer = switch (@typeInfo(Arg)) {
        .pointer => |p| p,
        .optional => |o| if (@typeInfo(o.child) == .pointer) @typeInfo(o.child).pointer else return "a context's argument is a pointer or an optional one, not " ++ @typeName(Arg),
        else => return "a context's argument is a pointer or an optional one, not " ++ @typeName(Arg),
    };
    if (pointer.size == .slice) return "a context's argument is one address, not the slice " ++ @typeName(Arg);
    switch (@typeInfo(pointer.child)) {
        .@"fn" => |f| if (!std.meta.eql(f.attrs.@"callconv", std.lang.CallingConvention.c))
            return "a function a context is handed is callconv(.c), as the C call that hands it over: not " ++ @typeName(Arg),
        else => {},
    }
    return null;
}

/// What a switch hands over: one address, which the side switched to may
/// write through.
fn checkMessage(comptime Message: type) void {
    const info = @typeInfo(Message);
    if (info != .pointer or info.pointer.size != .one or info.pointer.attrs.@"const") @compileError("a switch's message is a mutable single pointer, not " ++ @typeName(Message));
}

/// Zeroed bytes kept above a context's first frame, so that an unwinder
/// that reads past the outermost frame reads zeros inside the stack.
pub const headroom = 64;

/// A context that runs `entry(arg, message)` on `stack` when first switched
/// to; its switches carry `Message`s. The first frame goes below
/// `stack.top`, so what was carved above it stays; on Windows `stack`
/// learns what was committed for it. The stack is the context's until
/// `deinit`: nothing else may run on it. On a thread with a shadow stack
/// (`native.shadow_stacks`) the stack must have been made on one too, and
/// so has a shadow stack of its own for the context's calls.
pub fn init(stack: *Stack, comptime Arg: type, comptime Message: type, entry: Entry(Arg, Message), arg: Arg) Stack.ReachError!Context {
    return make(stack, Arg, Message, entry, arg, null);
}

/// As `init`, for a context whose code is called by the code that resumes it:
/// every switch to it must save the code it leaves in `resumer`, which stays
/// where it is until the context ends. Carve it from `stack` (`Stack.carve`)
/// before this: a walk by frame records goes only to higher addresses. A trace
/// taken on the context's stack then goes on from its first frame into the
/// code saved there, by its frame records and by its unwind table alike,
/// whichever code that is at the time. `trace` still ends at the first frame.
///
/// A switch costs what it did: the registers it saves in `resumer` are laid
/// out as a frame record. On Windows the first frame ends a trace, as after
/// `init`: the system's unwinder, and std's on it, leave no stack for another.
/// `shuttle.backtrace` goes on there too, for coroutines.
pub fn initUnder(stack: *Stack, comptime Arg: type, comptime Message: type, entry: Entry(Arg, Message), arg: Arg, resumer: *const Context) Stack.ReachError!Context {
    return make(stack, Arg, Message, entry, arg, resumer);
}

fn make(stack: *Stack, comptime Arg: type, comptime Message: type, entry: Entry(Arg, Message), arg: Arg, resumer: ?*const Context) Stack.ReachError!Context {
    const top = stack.top - headroom;
    try stack.reach(top - native.first_frame);
    // glint-ignore: P007 -- design: the headroom inside the stack, committed by `reach`; a stack's layout is address arithmetic over its reservation
    const above: *[headroom]u8 = @ptrFromInt(top);
    @memset(above, 0);
    if (native.shadow_stacks and stack.shadow.end == 0 and native.shadowStackPointer() != 0) noShadow();
    var trampoline = &native.trampoline;
    var link: usize = 0;
    if (!is_windows) if (resumer) |r| {
        trampoline = &native.trampolineUnder;
        link = native.recordOf(&r.registers);
    };
    const registers = native.initial(top, @intFromPtr(entry), @intFromPtr(arg), @intFromPtr(trampoline), link, stack.shadow); // safe: addresses, laid in the first frame and read back as functions and an argument
    return .{
        .registers = registers,
        // The system grows a stack to the page above the lowest it is told of,
        // which it never commits: the topmost page of the guard, however large that is.
        // A buffer is committed whole and never grows: it ends where it is committed to.
        .bounds = if (is_windows) .{ .base = stack.end, .limit = stack.limit, .deallocation = if (stack.inBuffer()) stack.bottom else stack.bottom - memory.pageSize() } else {},
        .fiber = sanitizer.create(),
        .carries = kindOf(Message),
    };
}

/// A context whose calls would go on the shadow stack of the thread
/// running it, and whose returns then fault far from here.
fn noShadow() noreturn {
    @branchHint(.cold);
    std.debug.panic("shuttle: a context made on a thread with a shadow stack, on a stack made without one", .{});
}

/// Ends a context made by `init` on `stack`, which must not be running:
/// the stack is free again. On Windows `stack` learns the pages its code
/// committed, so a context made on it next starts with them. With a shadow
/// stack, `stack` learns where the context left its restore token, where
/// the next context made on it starts.
pub fn deinit(c: *Context, stack: *Stack) void {
    sanitizer.destroy(c.fiber);
    if (is_windows) stack.limit = @min(stack.limit, c.bounds.limit);
    if (native.shadow_stacks and c.registers.ssp != 0) stack.shadow.ssp = c.registers.ssp;
    c.* = undefined;
}

/// Saves the running context into `from` and runs `to`, sending `message`.
/// Returns the message of the switch that resumes `from`. `from` must be
/// the running context and `to` a suspended one: a context made by `init`
/// and not yet run, or one that switched away. Every switch to a context
/// carries the `Message` its `init` named.
///
/// Inline, so a switch costs what the code around it holds in registers,
/// not every register a call keeps: a call and its return, to and from
/// different contexts, also cost the return predictor a miss each way,
/// four times the switch itself.
pub inline fn switchTo(from: *Context, to: *Context, comptime Message: type, message: ?Message) ?Message {
    comptime checkMessage(Message);
    // Both sides carry `Message`: `to` is switched to with one, and `from`
    // will be resumed with one.
    const kind = kindOf(Message);
    if (!to.carriesKind(kind)) mismatch(to, kind);
    if (!from.carriesKind(kind)) mismatch(from, kind);
    if (sanitizer.enabled) {
        from.fiber = sanitizer.current();
        sanitizer.switchTo(to.fiber);
    }
    const slot = insideSlot();
    from.inside = slot.*;
    slot.* = to.inside;
    const t: native.Transfer = if (is_windows)
        .{ .from = &from.registers, .to = &to.registers, .message = message, .bounds = teb.exchange(&from.bounds, &to.bounds) }
    else
        .{ .from = &from.registers, .to = &to.registers, .message = message };
    // glint-ignore: P007 -- boundary: the swap hands back the word the switch that resumed `from` sent, which every switch to `from` sends as a `Message`
    return @ptrCast(@alignCast(native.swap(&t).message));
}

/// A switch with a message `c` does not carry, to it or from it, which would
/// hand its code a word as the wrong type.
fn mismatch(c: *const Context, kind: *const Kind) noreturn {
    std.debug.panic("shuttle: a switch carrying {s} at a context whose switches carry {s}", .{ kind.name, c.carries.?.name });
}

/// The stack pointer of a suspended context: everything it keeps on its
/// stack lies above it.
pub fn stackPointer(c: *const Context) usize {
    return c.registers.sp;
}

/// The return addresses of a context made on `stack`, innermost first, into
/// `out`, ending at its first frame. Called from the context's
/// own code, the trace starts at the caller of `trace`; for a suspended
/// context, at the code that switched away. A suspended context's trace is
/// empty where frame pointers are omitted, but for Windows x64, where the
/// system's unwinder follows it.
pub noinline fn trace(c: *const Context, stack: *const Stack, out: []usize) []usize {
    return c.traceFrom(stack, @returnAddress(), out);
}

/// As `trace`, starting at the frame that returns to `first_address`
/// (an earlier frame's call site, which the caller kept), or at the
/// innermost frame when `first_address` is none of them. Where it starts
/// does not depend on how much `out` holds.
pub noinline fn traceFrom(c: *const Context, stack: *const Stack, first_address: usize, out: []usize) []usize {
    // Below the top: what is above it was carved, and may hold the saved
    // registers of the code that runs the context, the next frame outwards.
    const s = stack;
    if (s.contains(trace_.stackPointer())) return trace_.here(first_address, s.bottom, s.top, out);
    return trace_.suspended(&c.registers, s.bottom, s.top, first_address, out);
}
