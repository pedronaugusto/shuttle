//! Windows x64: the frames of code that is suspended, by the system's
//! unwinder. Its unwind tables say how each function's frame is laid out,
//! where the frame pointer register says nothing; a walk needs only where the
//! code stopped, and its stack.
const builtin = @import("builtin");
const std = @import("std");
const windows = std.os.windows;

/// Whether suspended code is walked here: elsewhere it is by frame records.
pub const available = builtin.target.os.tag == .windows and builtin.target.cpu.arch == .x86_64;

pub const Frames = struct {
    /// The registers of the frame reached. Those a switch does not save are
    /// zero until the unwinder reads them where the switching function did:
    /// a switch leaves none of them to the code it resumes.
    context: windows.CONTEXT,
    history: windows.UNWIND_HISTORY_TABLE,
    /// The stack the code is on.
    low: usize,
    high: usize,

    /// From the code that stopped at `pc` with these stack and frame
    /// pointers, on the stack `[low, high)`, all of it readable.
    pub fn init(pc: usize, sp: usize, fp: usize, low: usize, high: usize) Frames {
        var f: Frames = .{
            .context = std.mem.zeroes(windows.CONTEXT),
            .history = std.mem.zeroes(windows.UNWIND_HISTORY_TABLE),
            .low = low,
            .high = high,
        };
        f.context.Rip = pc;
        f.context.Rsp = sp;
        f.context.Rbp = fp;
        return f;
    }

    /// The next return address outwards, or null past the first frame, whose
    /// return address is zero. A frame that does not lie above the last one,
    /// inside the stack, ends the walk too.
    pub fn next(f: *Frames) ?usize {
        const c = &f.context;
        const sp = c.Rsp;
        if (c.Rip <= 1 or sp % 8 != 0 or sp < f.low or sp >= f.high) return null;
        var image_base: usize = 0;
        if (windows.ntdll.RtlLookupFunctionEntry(c.Rip, &image_base, &f.history)) |function| {
            var handler_data: ?*anyopaque = null;
            var establisher: usize = 0;
            _ = windows.ntdll.RtlVirtualUnwind(windows.UNW_FLAG_NHANDLER, image_base, c.Rip, function, c, &handler_data, &establisher, null);
        } else {
            // A function without an entry in the tables moves the stack
            // pointer nowhere: it points at the return address.
            c.Rip = @as(*const usize, @ptrFromInt(sp)).*;
            c.Rsp = sp + 8;
        }
        if (c.Rip <= 1 or c.Rsp <= sp or c.Rsp > f.high) return null;
        return c.Rip;
    }
};
