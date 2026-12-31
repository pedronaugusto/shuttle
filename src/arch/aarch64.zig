//! The switch on aarch64, for AAPCS64 (Linux and the BSDs), Apple's variant
//! and Windows.
//!
//! The assembly saves the stack pointer, the frame pointer (x29), where to
//! resume, the link register (x30) and FPCR, the floating-point control
//! register. Every other register is declared clobbered, so the compiler
//! saves the callee-saved ones in the switching function's own frame: x19 to
//! x28 and d8 to d15 (the low halves of v8 to v15).
//!
//! The link register is kept by the assembly itself, not left to a clobber:
//! LLVM takes the clobber only as `lr`, and std's `Io.fiber.contextSwitch`
//! names it `x30`, which LLVM drops. Optimized code then kept a pointer in
//! x30 across a switch and found the other context's there after it. x18 is
//! the platform register on Apple targets and Windows, which LLVM never
//! allocates there and ignores in a clobber list; on Linux it is an ordinary
//! temporary and the clobber counts.
//!
//! Where a switch branches, to the resume address or a new context's
//! trampoline, a `bti j` (spelt `hint #36`, which assembles for every
//! target) marks the target as one `br` may reach: on pages guarded by
//! branch target identification any other faults. It is a no-op where BTI
//! is absent or off. Return addresses signed with pointer authentication
//! (`-mbranch-protection=pac-ret`) need nothing from the switch: each
//! context's code signs and checks them against its own stack pointer,
//! which the switch keeps, and a walk strips them (`returnAddress`).
const builtin = @import("builtin");
const std = @import("std");
const teb = @import("../teb.zig");

const is_windows = builtin.target.os.tag == .windows;

/// Whether x18 is the platform register here, which LLVM never allocates and
/// refuses in a clobber list: Apple targets, Windows, Android and Fuchsia.
pub const reserves_x18 = builtin.target.os.tag.isDarwin() or is_windows or builtin.target.os.tag == .fuchsia or builtin.target.abi.isAndroid() or
    @import("std").Target.aarch64.featureSetHas(builtin.target.cpu.features, .reserve_x18);

/// The floating-point control state a context keeps: FPCR (rounding mode,
/// flush-to-zero, default NaN and the trap enables).
pub const Control = extern struct { fpcr: u64 };

/// A suspended context's registers.
pub const Registers = extern struct {
    sp: usize,
    fp: usize,
    pc: usize,
    lr: usize,
    control: Control,
};

/// What a switch hands from one side to the other; on Windows also the
/// stack bounds it exchanges.
pub fn Transfer(comptime Message: type) type {
    return if (is_windows) extern struct {
        from: *Registers,
        to: *Registers,
        message: ?Message,
        bounds: teb.Exchange,

        comptime {
            if (@offsetOf(@This(), "message") != 16 or @offsetOf(@This(), "bounds") != 24) @compileError("the switch reads these offsets");
        }
    } else extern struct {
        from: *Registers,
        to: *Registers,
        message: ?Message,

        comptime {
            if (@offsetOf(@This(), "message") != 16) @compileError("the switch reads this offset");
        }
    };
}

comptime {
    if (@offsetOf(Registers, "lr") != 24 or @offsetOf(Registers, "control") != 32) @compileError("the switch reads these offsets");
}

pub fn control() Control {
    return .{ .fpcr = asm volatile ("mrs %[r], fpcr"
        : [r] "=r" (-> u64),
    ) };
}

/// Saves the running context into `t.from`, loads `t.to` and runs it.
/// Returns the transfer that resumed this context later; it travels in x1,
/// where a new context's entry takes its second argument. On Windows the
/// stack bounds are exchanged last, just before the stack pointer moves
/// (`teb`).
pub inline fn swap(comptime Message: type, t: *const Transfer(Message)) *const Transfer(Message) {
    return asm volatile (
        \\ ldp x0, x2, [x1]
        \\ mov x3, sp
        \\ adr x4, 0f
        \\ stp x3, x29, [x0]
        \\ stp x4, x30, [x0, #16]
        \\ mrs x5, fpcr
        \\ str x5, [x0, #32]
        \\ ldr x6, [x2, #32]
        \\ cmp x5, x6
        \\ b.eq 1f
        \\ msr fpcr, x6
        \\ 1:
        \\
    ++ (if (is_windows) exchange else "") ++
        \\ ldp x3, x29, [x2]
        \\ ldp x4, x30, [x2, #16]
        \\ mov sp, x3
        \\ br x4
        \\ 0:
        \\ hint #36
        : [received] "={x1}" (-> *const Transfer(Message)),
        : [sent] "0" (t),
        : clobbers);
}

/// Windows: the thread information block's stack fields saved into the
/// transfer's `bounds.save` and loaded from its `bounds.load`, in x7 to x10.
const exchange = std.fmt.comptimePrint(
    \\ ldp x7, x8, [x1, #24]
    \\ ldr x9, [x1, #40]
    \\ ldr x10, [x7, #{0d}]
    \\ str x10, [x8]
    \\ ldr x10, [x7, #{1d}]
    \\ str x10, [x8, #8]
    \\ ldr x10, [x7, #{2d}]
    \\ str x10, [x8, #16]
    \\ ldr x10, [x9]
    \\ str x10, [x7, #{0d}]
    \\ ldr x10, [x9, #8]
    \\ str x10, [x7, #{1d}]
    \\ ldr x10, [x9, #16]
    \\ str x10, [x7, #{2d}]
    \\
, .{ teb.base_offset, teb.limit_offset, teb.deallocation_offset });

/// Every register the code on the other side may change, but the stack and
/// frame pointers and the transfer's own, which is the output: an input
/// register also named as a clobber made LLVM drop the move into it in
/// optimized builds.
const clobbers: @import("std").lang.assembly.Clobbers = .{
    .x0 = true,
    .x2 = true,
    .x3 = true,
    .x4 = true,
    .x5 = true,
    .x6 = true,
    .x7 = true,
    .x8 = true,
    .x9 = true,
    .x10 = true,
    .x11 = true,
    .x12 = true,
    .x13 = true,
    .x14 = true,
    .x15 = true,
    .x16 = true,
    .x17 = true,
    .x18 = !reserves_x18,
    .x19 = true,
    .x20 = true,
    .x21 = true,
    .x22 = true,
    .x23 = true,
    .x24 = true,
    .x25 = true,
    .x26 = true,
    .x27 = true,
    .x28 = true,
    .lr = true,
    .v0 = true,
    .v1 = true,
    .v2 = true,
    .v3 = true,
    .v4 = true,
    .v5 = true,
    .v6 = true,
    .v7 = true,
    .v8 = true,
    .v9 = true,
    .v10 = true,
    .v11 = true,
    .v12 = true,
    .v13 = true,
    .v14 = true,
    .v15 = true,
    .v16 = true,
    .v17 = true,
    .v18 = true,
    .v19 = true,
    .v20 = true,
    .v21 = true,
    .v22 = true,
    .v23 = true,
    .v24 = true,
    .v25 = true,
    .v26 = true,
    .v27 = true,
    .v28 = true,
    .v29 = true,
    .v30 = true,
    .v31 = true,
    .z0 = true,
    .z1 = true,
    .z2 = true,
    .z3 = true,
    .z4 = true,
    .z5 = true,
    .z6 = true,
    .z7 = true,
    .z8 = true,
    .z9 = true,
    .z10 = true,
    .z11 = true,
    .z12 = true,
    .z13 = true,
    .z14 = true,
    .z15 = true,
    .z16 = true,
    .z17 = true,
    .z18 = true,
    .z19 = true,
    .z20 = true,
    .z21 = true,
    .z22 = true,
    .z23 = true,
    .z24 = true,
    .z25 = true,
    .z26 = true,
    .z27 = true,
    .z28 = true,
    .z29 = true,
    .z30 = true,
    .z31 = true,
    .p0 = true,
    .p1 = true,
    .p2 = true,
    .p3 = true,
    .p4 = true,
    .p5 = true,
    .p6 = true,
    .p7 = true,
    .p8 = true,
    .p9 = true,
    .p10 = true,
    .p11 = true,
    .p12 = true,
    .p13 = true,
    .p14 = true,
    .p15 = true,
    .ffr = true,
    .fpcr = true,
    .fpsr = true,
    .nzcv = true,
    .memory = true,
};

/// Bytes the first frame takes below the top it is laid out at.
pub const first_frame = 16;

/// The registers that start `entry(arg, message)` with its first frame below
/// `top` (16-aligned): [sp] the argument, [sp + 8] the entry. x30 is zero, and
/// x29 `link`: zero for none, or under `trampolineUnder`, which says the code
/// that resumes the context called it, that code's frame record (`recordOf`).
/// Outside Windows the trampoline calls the entry, and its unwind table says
/// nothing called it; on Windows it branches in with x30 zero, which ends a
/// walk there.
pub fn initial(top: usize, entry: usize, arg: usize, pc: usize, link: usize, _: Shadow) Registers {
    const sp = top - first_frame;
    const slots: [*]usize = @ptrFromInt(sp);
    slots[0] = arg;
    slots[1] = entry;
    return .{ .sp = sp, .fp = link, .pc = pc, .lr = 0, .control = control() };
}

/// Outside Windows: from the first frame to the entry.
const call_entry =
    \\ hint #36
    \\ ldp x0, x9, [sp]
    \\ ldr x1, [x1, #16]
    \\ blr x9
    \\ brk #1
;

pub fn trampoline() callconv(.naked) noreturn {
    if (is_windows) asm volatile (
        \\ hint #36
        \\ ldp x0, x9, [sp]
        \\ ldr x1, [x1, #16]
        \\ br x9
    ) else asm volatile (
        \\ .cfi_undefined lr
        \\
    ++ call_entry);
}

/// The first instructions of a context whose caller is the code that resumes
/// it, outside Windows. x29 holds `recordOf` that code's saved registers from
/// here until the entry saves it, and the unwind table reads the caller's
/// stack pointer, frame pointer and resume address from there: its frame ends
/// just past them.
pub fn trampolineUnder() callconv(.naked) noreturn {
    asm volatile (
        \\ .cfi_def_cfa x29, 16
        \\ .cfi_offset lr, -8
        \\ .cfi_offset x29, -16
        \\ .cfi_offset sp, -24
        \\
    ++ call_entry);
}

/// The running code's stack pointer.
pub inline fn stackPointer() usize {
    return asm volatile ("mov %[sp], sp"
        : [sp] "=r" (-> usize),
    );
}

/// `pointer` itself, which the compiler cannot know: it passes through a register
/// that the processor's code might have changed.
pub inline fn afresh(comptime T: type, pointer: *T) *T {
    return asm volatile (""
        : [address] "=r" (-> *T),
        : [given] "0" (pointer),
    );
}

/// The frame record a walk follows: [fp] the caller's frame pointer,
/// [fp + 8] the return address.
pub const record_caller = 0;
pub const record_return = 8;

/// A frame record's two words.
pub const Record = extern struct { caller: usize, return_address: usize };

/// The frame record of the frame pointer `fp`. The walk has seen that the two words
/// lie in a stack, aligned.
pub fn recordAt(fp: usize) *const Record {
    comptime {
        if (@offsetOf(Record, "return_address") != record_return - record_caller) @compileError("a record is laid out as the calling convention says");
    }
    return @ptrFromInt(fp);
}

/// A suspended context's registers as a frame record of the code that was
/// suspended: its frame pointer and where it resumes lie as a function's
/// prologue leaves them. What a frame pointer holds that points at it.
pub fn recordOf(registers: *const Registers) usize {
    comptime {
        if (@offsetOf(Registers, "pc") - @offsetOf(Registers, "fp") != record_return - record_caller or @offsetOf(Registers, "sp") != 0 or @offsetOf(Registers, "fp") != 8)
            @compileError("the first frame's unwind table reads these offsets");
    }
    return @intFromPtr(registers) + comptime (@offsetOf(Registers, "fp") - record_caller); // safe: an address, kept as a number
}

/// A return address as a frame record holds it, without the pointer
/// authentication code that code compiled with return-address signing
/// keeps in its top bits. XPACLRI (`hint #7`) is in the hint space: where
/// pointer authentication is absent it does nothing, and an unsigned
/// address comes back as it was.
pub fn returnAddress(saved: usize) usize {
    return asm ("hint #7"
        : [address] "={lr}" (-> usize),
        : [saved] "0" (saved),
    );
}

/// No shadow stacks here: a context's calls are checked by nothing but
/// its own stack.
pub const shadow_stacks = false;
pub const Shadow = struct {};

pub fn shadowStackPointer() usize {
    return 0;
}

pub fn shadowFor(_: usize) error{SystemResources}!Shadow {
    return .{};
}

pub fn releaseShadow(_: Shadow, _: usize) void {}
