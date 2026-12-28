//! Stack traces of a context, walked by frame pointer inside its own stack.
//!
//! std's unwinder is not used on a context's stack where frame records can
//! be followed instead: on aarch64 Darwin it restores a frame's saved
//! registers reading up from its frame pointer, and past a context's first
//! frame that read leaves the stack and faults (a crash there then hung on
//! the unwinder's own lock). The walk here reads only frame records inside
//! the bounds it is given, and ends at the first frame, whose caller is
//! zero. On Windows x64 frame pointers do not point at the saved frame
//! pointer (LLVM sets rbp anywhere in the frame there, as the unwind tables
//! say where), so the trace there is the system's unwinder's, which a context's
//! zero return address ends: std's capture for the running code, `unwind.zig`
//! for suspended code.
const builtin = @import("builtin");
const std = @import("std");
const native = @import("arch.zig").native;
const unwind = @import("unwind.zig");

/// Whether frame records can be followed: not where frame pointers are
/// omitted (`-fomit-frame-pointer`), nor on Windows x64.
pub const by_records = !builtin.omit_frame_pointer and !(builtin.target.os.tag == .windows and builtin.target.cpu.arch == .x86_64);

/// Whether suspended code can be walked: by its frame records, or on Windows
/// x64 by the system's unwinder.
pub const suspended_available = by_records or unwind.available;

/// The largest frame a walk steps over; a larger step is a broken chain.
pub const max_frame = 16 * 1024 * 1024;

/// The return addresses of the frames from the one whose frame pointer is
/// `start`, innermost first, into `out`: while each frame record lies inside
/// `[low, high)`, up to a frame whose caller or return address is zero. They
/// start at the frame that returns to `first`, however many lie below it, or
/// at the innermost one when `first` is null or no frame returns to it.
pub fn walk(start: usize, low: usize, high: usize, first: ?usize, out: []usize) []usize {
    if (!by_records) return out[0..0];
    var fp = start;
    var kept: Kept = .{ .out = out, .wait_for = first };
    while (kept.wants()) {
        const record_low = fp +% @as(usize, @bitCast(@as(isize, @min(native.record_caller, native.record_return))));
        const record_high = record_low +% 2 * @sizeOf(usize);
        if (fp % @alignOf(usize) != 0 or record_low < low or record_high > high or record_high < record_low) break;
        const caller = load(fp, native.record_caller);
        const ra = native.returnAddress(load(fp, native.record_return));
        if (ra <= 1) break;
        kept.add(ra);
        // The stack grows down: a caller's frame is above its callee's, and
        // not further than any frame is large.
        if (caller <= fp or caller - fp > max_frame) break;
        fp = caller;
    }
    return kept.taken();
}

/// The return addresses a walk keeps, as it meets them innermost first.
const Kept = struct {
    out: []usize,
    n: usize = 0,
    /// The return address the trace starts at. Until it is met `out` holds
    /// the innermost frames, which are the trace if it never is.
    wait_for: ?usize,

    fn wants(k: *const Kept) bool {
        return k.wait_for != null or k.n < k.out.len;
    }

    fn add(k: *Kept, ra: usize) void {
        if (k.wait_for == ra) {
            k.wait_for = null;
            k.n = 0;
        }
        if (k.n == k.out.len) return;
        k.out[k.n] = ra;
        k.n += 1;
    }

    fn taken(k: *const Kept) []usize {
        return k.out[0..k.n];
    }
};

/// As `walk`, for the code suspended with `registers`: the frames that called
/// the function which switched away. Empty where neither its frame records nor
/// the system's unwinder can be followed (`suspended_available`).
pub fn suspended(registers: *const native.Registers, low: usize, high: usize, first: ?usize, out: []usize) []usize {
    if (!unwind.available) return walk(registers.fp, low, high, first, out);
    var kept: Kept = .{ .out = out, .wait_for = first };
    var frames: unwind.Frames = .init(registers.pc, registers.sp, registers.fp, low, high);
    while (kept.wants()) kept.add(frames.next() orelse break);
    return kept.taken();
}

fn load(fp: usize, comptime offset: comptime_int) usize {
    const at = fp +% @as(usize, @bitCast(@as(isize, offset)));
    // glint-ignore: P007 -- design: `walk` checked the record lies inside the stack
    return @as(*const usize, @ptrFromInt(at)).*;
}

/// The running code's frame pointer.
pub inline fn framePointer() usize {
    return @frameAddress();
}

/// The running code's stack pointer: which stack the code runs on, also
/// where frame pointers are omitted and the frame pointer register holds
/// anything.
pub inline fn stackPointer() usize {
    return switch (builtin.target.cpu.arch) {
        // glint-ignore: P007 -- boundary: reads the stack pointer register
        .x86_64 => asm volatile ("movq %%rsp, %[sp]"
            : [sp] "=r" (-> usize),
        ),
        // glint-ignore: P007 -- boundary: reads the stack pointer register
        .aarch64 => asm volatile ("mov %[sp], sp"
            : [sp] "=r" (-> usize),
        ),
        // glint-ignore: P007 -- boundary: reads the stack pointer register
        .riscv64 => asm volatile ("mv %[sp], sp"
            : [sp] "=r" (-> usize),
        ),
        else => @frameAddress(),
    };
}

/// The running code's return addresses, innermost first, into `out`, from
/// the frame that returns to `first` (the caller's caller of this function,
/// when it is `@returnAddress()` of that caller), or from the innermost when
/// none returns there, to the stack's first frame inside `[low, high)`.
pub noinline fn here(first: usize, low: usize, high: usize, out: []usize) []usize {
    if (builtin.target.os.tag == .windows and builtin.target.cpu.arch == .x86_64) {
        const from = std.debug.captureCurrentStackTrace(.{ .first_address = first }, out).return_addresses;
        if (from.len > 0) return from;
        // std's capture is empty when no frame returns to `first`.
        return std.debug.captureCurrentStackTrace(.{}, out).return_addresses;
    }
    // Not a tail call: the walk starts at this function's own frame.
    return @call(.never_tail, walk, .{ @frameAddress(), low, high, first, out });
}
