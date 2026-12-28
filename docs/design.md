# Architecture

shuttle owns switching between stacks and the stacks themselves: the switch
for each architecture and ABI, the first frame of a context, stacks with
guards, pools of them, and the coroutines, generators and handoff built on
the switch. Scheduling is the caller's. Its runtime closure is shuttle → aegis
→ std.

This describes the implementation in this repository. Change it with the code
when an owner, an invariant or a decision changes.

## Layers and owners

[ci/layers.zig](../ci/layers.zig) checks the production import graph. Layers
are ordered lowest first; imports stay within a layer or go down. Paths are
under `src/`.

| Layer | Files and responsibility |
|---|---|
| Platform | `memory.zig` reserves, commits, guards and releases address space; `teb.zig` reads and writes the Windows thread information block's stack fields; `thread_stack.zig` finds where the running thread's own stack lies; `unwind.zig` walks suspended code by the system's unwinder on Windows x64; `sanitizer.zig` is ThreadSanitizer's fiber interface; `arch/x86_64.zig`, `arch/aarch64.zig` and `arch/riscv64.zig` own each architecture's switch, control state, first frame and trampoline. |
| The switch | `arch.zig` picks this architecture's. |
| Traces and stacks | `trace.zig` walks frame records inside given bounds; `Stack.zig` owns one stack, of its own reservation or in the caller's memory: its layout, guard, Windows commit and Valgrind registration. |
| Pools and contexts | `Pool.zig` owns size classes of stacks in one reservation, their free lists, which stacks have been made usable, and their Valgrind registrations for the pool's life; `Context.zig` owns a context's saved state and `switchTo`. A context is what a switch saves and no more (registers; what its code runs inside; the message type its switches carry; on Windows the stack bounds; under ThreadSanitizer the fiber): the stack it runs on is its maker's, and `init`, `deinit` and the traces are given it, so a scheduler that keeps thousands of contexts keeps only a stack's number beside each (`Pool.number`, `Pool.stackOf`). |
| Handoff and panics | `handoff.zig` owns the switch whose other side finishes it; `Panic.zig` owns a coroutine's recorded panic and its printing. |
| Coroutines | `coroutine.zig` owns `Coroutine`, the thread's running coroutine and the panic handler. |
| Generators, overflows and the running code | `generator.zig` wraps a coroutine as an iterator; `overflow.zig` names a stack overflow; `running.zig` answers for the stack the running code is on. |
| Public | `shuttle.zig`. |

## The switch

`switchTo` is inline: a switch costs what the code around it holds in
registers. A call to a switch and its return go to and from different
contexts, so each costs the return predictor a miss, which measured four
times the switch itself.

The assembly saves, into the context switching away, and loads, from the one
switched to:

| | Saved by the assembly | Saved by the compiler, as clobbered | Never touched |
|---|---|---|---|
| x86_64 System V | rsp, rbp, resume address, MXCSR, x87 control word; on Linux the shadow stack pointer | rbx, r12–r15 | fs, gs |
| x86_64 Windows | as System V | rbx, rdi, rsi, r12–r15, xmm6–xmm15 | gs |
| aarch64 (Linux, Apple, Windows) | sp, x29, x30, resume address, FPCR | x19–x28, d8–d15 | x18 where it is the platform register (Apple, Windows) |
| riscv64 | sp, s0, ra, resume address, fcsr (with F) | s1–s11, fs0–fs11 | gp, tp |

Every other register is declared clobbered, and LLVM takes a clobber only by a
name it knows for that register on that CPU. The vector registers are named
`xmm`, `ymm` and `zmm`: without AVX-512 there is no `zmm`, the clobber is
dropped, and values in `xmm` registers did not survive a switch (on Windows,
`xmm6`–`xmm15`, which a call keeps, were left to the next context). The
aarch64 link register is kept by the assembly: LLVM takes its clobber only as
`lr`, drops `x30`, and optimized code once kept a pointer in x30 across a
switch. Two classes have no name in Zig's clobbers at all. AVX-512's mask
registers, k0 to k7, are outputs of the switch that nothing reads, which tells
the compiler the same. APX's r16 to r31 are more than a statement may have
outputs, so a build with them calls the switch: a call keeps none of them, but
on Windows perhaps r30 and r31, which the called function has as outputs and so
saves where a call keeps them. x18 is named only where LLVM allocates it. An input register is never
also named as a clobber: LLVM then dropped the move into it in optimized
builds. The transfer register is an output of the switch, tied to its input.

The floating-point control state is callee-saved under System V and Windows
(MXCSR's control bits and the x87 control word) and belongs to the thread
under AAPCS64 and the RISC-V ABI (FPCR, fcsr). A context is a thread of
control as far as its code can tell, so each keeps its own. A new context starts with the state of
the thread that made it. The control registers are written only when the two
contexts' states differ: writing them costs more than the comparison.

A switch carries a message each way: the switching side passes a pointer to a
transfer on its stack, and the resumed side reads it at once, while the
switching side is suspended. On Windows a switch saves the thread information
block's stack base, limit and deallocation stack into the context it leaves
and loads the next one's.

### The first frame

A context's stack holds, from its top down, whatever was carved from it (a
coroutine's state and arguments), 64 zeroed bytes, then the first frame: the
argument and the entry. The trampoline loads them, takes the first message
from the transfer, and calls the entry with the stack aligned as a call
leaves it (8 mod 16 on x86_64). Outside Windows its unwind table marks the
return address undefined, which is how DWARF says a frame has no caller; on
Windows, whose unwinder reads no table there, it jumps in with a zero return
address. Either way debuggers, std's unwinder and `trace.walk` end there; the
zeroed bytes keep an unwinder that reads past the outermost frame inside the
stack.

### A first frame with a caller

A coroutine's code has a caller: the code that runs it, which waits, its frame
whole, until the coroutine yields. `Context.initUnder` says so in the first
frame. A switch saves the code it leaves as stack pointer, frame pointer and
resume address, in that order, and the last two are laid out as a frame record
is. So the new context starts with its frame pointer at the record inside the
resumer's saved registers, where every switch to it writes afresh, and with a
second trampoline, whose unwind table reads the caller's three registers from
the same place. Nothing is added to a switch. A walk by frame records and one by
unwind tables both step from the first frame to where the caller resumes, and on
through its frames: the callee-saved registers a switch does not save are in the
frame of the function that switched, where its own table finds them.

| | Frame pointer at the start | The first frame's table |
|---|---|---|
| x86_64 System V | saved rsp + 8 | frame ends at rbp + 16; rip, rbp, rsp at −8, −16, −24 |
| aarch64 (Linux, Apple) | saved sp + 8 | frame ends at x29 + 16; lr, x29, sp at −8, −16, −24 |
| riscv64 | saved sp + 24 | frame ends at s0; ra, s0, sp at −8, −16, −24 |
| Windows | 0 | none: as any context's |

The resumer's registers are carved from the context's stack, above the first
frame, as a walk by frame records goes only upwards. From there the caller's
stack may lie anywhere. shuttle's walk takes each stack by itself, with its
bounds; std's walk by unwind tables does not compare them; its walk by frame
records alone, used where there are no tables, stops at a caller on a lower
stack.

On Windows the unwind tables cannot say it. The system's unwinder takes the
caller's stack pointer from the frame just walked, and it, std's unwinder over
it and exception dispatch all stop where the stack pointer leaves the thread
information block's bounds, which are the running stack's. Nothing in the
language or the system describes a second stack to them, so there only
`backtrace` goes on.

`backtrace` walks the running coroutine's own frames, then takes each caller
in turn from its saved registers: the coroutine it is in, or the thread. A
caller's frames are walked only inside the bounds of a stack that is known
(`remaining` has the same list), so it reads no address on trust; where they
are not known it ends at the address the caller resumes at. Suspended code is
walked by frame records, and on Windows x64 by `RtlVirtualUnwind` from the saved
stack pointer (`unwind.zig`), which also gives a suspended context a trace
there. A coroutine's recorded panic and an overflow's trace end at the
coroutine's first frame: each coroutine's is printed by itself.

### Shadow stacks, landing pads and signed returns

Where a switch jumps, to the resume address or a new context's trampoline,
the target is a landing pad: `endbr64` on x86_64 (CET indirect branch
tracking), `bti j` on aarch64 (branch target identification). Both are
no-ops where the feature is off. Return addresses signed with pointer
authentication (`pac-ret`) need nothing more: each context's code signs and
checks against its own stack pointer, which the switch keeps. A walk strips
the code from the addresses it reads (XPACLRI).

A CET shadow stack holds a copy of every return address, and a return
whose address differs faults. On Linux x86_64 a thread has one when the
program asks (`arch_prctl`, as glibc does for a program built for it); a
context then needs its own, or its calls would go on the thread's. A stack
made on such a thread gets one as large as its usable bytes
(`map_shadow_stack`, a restore token in its top word), and a pool keeps
each of its stacks' for the pool's life. The switch saves the shadow stack
pointer of the context it leaves (RDSSP, a no-op without a shadow stack,
leaves zero) and, when the next context has one, takes its restore token
(RSTORSSP), leaving one on the shadow stack it left (SAVEPREVSSP), just
below the pointer it saved. A finished context's token is wherever it last
switched away, a few calls deep; the next context on the stack starts
there, and its trampoline pops the entries above (INCSSP) so that it
starts at the end, as a fresh one does. Without that a stack used again
and again would run out of shadow stack.

None of this is on Windows, which switches a thread's shadow stack only
for its fibers, nor with Zig's own x86_64 backend, which encodes none of
these instructions (Debug builds take `-fllvm`). arm64's Guarded Control
Stack is not done.

## Stacks

A stack is reserved address space: a guard below the usable bytes, then the
usable bytes. It is reserved so that any access faults, and made usable by
`Stack.prepare`. Elsewhere than Windows the usable bytes are made readable and
writable and the system commits each page as it is touched; the guard is the
reservation's own no-access pages, or, where Linux has guard regions (6.13 and
later), a guard region in committed memory, which splits no mapping. A test
requires them on every kernel from 6.13 and checks a pool's neighbours are one
mapping, and a fault case overflows into one; the hosted Linux runners
(Ubuntu 26.04) run both. On Linux
the reservation is marked as a stack (no transparent huge pages, 6.7 and later)
and charged no swap; OpenBSD, which refuses a stack pointer into memory not
mapped as a stack and maps a stack only read-write, maps the usable bytes again
in place. On Windows the top pages are committed, with a guard page below them;
the system commits further pages as the stack grows, because the switch keeps
the thread information block's bounds on the running stack; the guard below
the stack is never committed, and reaching it raises the system's stack
overflow. The system takes the lowest page of those bounds for the one it
never commits, so they end one page below the usable bytes, whatever the
guard's size. `Stack.reach` commits what the thread making a context writes
there, since the system grows a stack only for the thread running on it. It
makes the new guard page before it takes the old one away, so a commit the
system refuses (`error.SystemResources`) leaves a stack that still grows.

Zig emits no stack probes on aarch64, nor on x86_64 in ReleaseFast: a frame
larger than the guard can step over it. `Options.guard` makes it larger.

### Stacks in the caller's memory

`Stack.initBuffer` lays a stack in memory the caller has: its ends rounded
inwards to 16 bytes, no guard, nothing committed or released. It is the same
`Stack`, so contexts, coroutines and carving take it as any other; a stack
whose base is its bottom has no guard, and that is all that tells it apart.
Its pages are never given back (`discard` does nothing), as they are not
shuttle's.

There is no check that finds an overflow of it. The switch compares nothing
(it would cost every switch, and find an overflow only after the damage), so
the documentation says what happens instead: what lies below is overwritten.
A caller with its own mapping can keep a page there that faults, and the
segfault handler names the overflow by the stack pointer beside it.

On Windows the bounds a switch installs say the stack is committed whole and
ends at the buffer, so the system never tries to grow it into its neighbour's
memory. Its start is rounded up to a page there, since stack probes step from
the lowest committed byte a page at a time.

### How much is left

`remaining` is the distance from the stack pointer to the lowest byte the
running code may reach. A coroutine's stack is known (`current`), so there it
is a subtraction. A thread's own stack is nobody's `Stack`, and each system
says where it lies in its own way (`thread_stack.zig`):

| System | Asked of |
|---|---|
| Windows | the thread information block, which a switch keeps on the running stack: so it is known in a plain context too |
| Darwin | `pthread_get_stackaddr_np`, `pthread_get_stacksize_np` |
| FreeBSD, with libc | `pthread_attr_get_np` |
| Linux, a thread libc made | `pthread_getattr_np` |
| Linux, any other thread | the mapping in `/proc/self/maps` that holds the thread's thread-local storage, which std lays above the stack, over a guard no mapping merges with |
| Linux, the main thread | the mapping named `[stack]`, grown to `RLIMIT_STACK` and no nearer the mapping below than the kernel lets it |
| NetBSD, OpenBSD and others | not known |

musl's `pthread_getattr_np` gives a main thread only what it has grown to,
which would be kept and wrong a page later, so the main thread is measured the
same way with every libc. The answer is kept for the thread, in a thread-local
read through a function that is not inlined. An answer that does not hold the
stack pointer is not used: on a signal handler's stack, or a plain context's,
the result is null and not another stack's. A context does not keep its stack,
so its maker's `Stack` answers for it.

On Windows an overflow is raised when the lowest page but one is touched, so
what is left ends above it. The mapping text is parsed as it is read, half a
KiB at a time, as whoever asks may have little stack left.

### Pools

`Pool.init` guarantees the reservation and the counts, and does nothing per
stack: every stack of every class is laid out, each with its own guard, in one
mapping that faults on any access. No later step fails for address space, and
a pool of 16,384 stacks is one mapping holding no page tables (it was 9 ms on
a Mac and 16.5 ms on Linux, with about 8 MiB of page tables, when `init`
guarded every stack). A stack is made usable the first time it is
handed out and stays so for the pool's life, so taking it again makes no
system call; the stacks in use cost what their code touches, the rest cost
address space.

Making a stack usable can fail mid-run, where the system refuses the charge:
Linux under strict overcommit (the reservation is charged nothing; a commit
is charged), Linux at `vm.max_map_count`, Windows at its commit limit, or a
guard region the kernel cannot install. That is `error.SystemResources` from
`take`, never a crash: the stack goes on a list of those not made, and a later
`take` that finds none given back tries it again. A scheduler maps the error to its spawn's
refusal (reactor: `error.ConcurrencyUnavailable`).

Free stacks are a lock-free stack of indices with a tag against reuse; the
last stack given back is the next handed out, so the stacks in use stay warm,
and a stack never handed out (each class's next, by an atomic counter) is
taken only when no stack given back is free, so the stacks a program has made
are the ones it uses. Without guard regions each stack made usable is a
mapping of its own beside a no-access one, about two entries per stack against
Linux's `vm.max_map_count`, so `init` refuses a count that could reach it;
with them stacks made side by side merge into one mapping. On Windows a stack
given back keeps what its code committed.

## Coroutines

A coroutine's state (its context, the context of whoever runs it, its value
slot and its panic record) and the body's arguments are carved from the top of
its stack, so `init` allocates nothing and the coroutine never moves. `next`
writes the input, switches in, and reads what the body yielded or returned.
`yield` writes the value and switches back. Ending a suspended coroutine sets
its cancel flag and runs it: `yield` returns `error.Canceled`, at once on
every later call, and the body's `try` returns through its defers.

### A call on another stack

`onStack` is a coroutine that never yields: made on the stack it is given, run
once, ended. That is all of it, and what makes it a call: the code that called
it is suspended until it returns, on the same thread and in the same task, so a
cancel of the task reaches an `Io` call in it. A yield of an enclosing
coroutine leaves from it and comes back to it: a switch saves the code that
runs, whichever stack that is on. A panic in it is the caller's (below), an
overflow of its stack is named, and `remaining` answers for that stack.

The function's errors and the two of making its first frame come in one set, as
a caller of a call that can fail expects; the price is that a function that
returns one of those two itself is not told from a stack that was refused.

### Panics

`shuttle.panic` is a std panic handler. When the panicking code runs on the
stack of the coroutine this thread runs, it copies the message (up to 256
bytes) and walks the coroutine's frames inside its stack, from the panic to its
first frame (up to 32), then switches out of the coroutine for good. Its stack
is not unwound: what it held, it holds still. `next` panics with the record
again through the program's handler, so a coroutine that ran it hands it on
in turn, each recording the one it came from as its cause; at the outermost
code the handler prints each coroutine's trace, innermost first, and std's
handler ends the process. `tryNext` returns `error.Panicked` instead.

### Stack overflow

`shuttle.handleSegfault` is a std segfault handler; std runs it on the
alternate signal stack it gives each thread. A fault in the guard below the
running coroutine's stack is that coroutine's overflow; a fault just around
the faulting code's stack pointer (within a page below it, or 256 KiB above)
is an overflow of whatever stack that is. Either is named, its frames walked
by frame record inside the stack and printed, and the process ends: std's
unwinder is not used on an overflowed stack, as on x86_64 macOS it walked one
without end. Any other fault goes to std's handler. On Windows the system
raises its own stack overflow, which std names.

## Moving between threads

A suspended context may be resumed on any thread, and a coroutine run from one
thread after another. What that asks of the code:

- **Publish only once saved.** A context that puts itself where another thread
  can take it (a run queue, a wait list) must not be visible there before its
  registers are saved, or that thread may resume it from half-written state.
  `handoff.switchTo` does the publishing on the side switched to, once the
  switch is complete; every switch to a context that takes part must be one of
  those, and every context made for it must start at `handoff.entry`.
- **One thread at a time.** A context or a coroutine runs on one thread at a
  time; resuming one twice at once is a race the switch does not prevent.
- **Thread-local variables.** The compiler may compute a thread-local
  variable's address before a switch and use it after; once a context may
  have moved, that address is the old thread's. Read thread-local state
  through a function the compiler does not inline after a switch that may move
  the context. shuttle's own thread-local state, what the running code runs
  inside (the running coroutine), belongs to the context, not the thread:
  every switch saves the thread's into the context it leaves (`inside`) and
  installs the one it resumes. A coroutine whose body a runtime suspended in
  an `Io` call and resumed on another thread is the running coroutine there,
  so its panic is handed back and its overflow named. The panic on its way from
  one coroutine to the code that ran it, between `Panic.raise` and the handler,
  belongs to the thread, and is set and taken in functions of their own that are
  not inlined into the code around a switch. A coroutine's own
  context names it; a context from `init` or `.{}` names nothing.
- **Thread-owned locks and state.** A mutex the OS ties to the thread that
  locked it, `errno`, `GetLastError` and a thread's signal mask belong to the
  thread, not to the context: do not hold such a lock across a switch that may
  move the context.
- **Windows.** The stack bounds move with the context. Fiber local storage,
  `SetThreadStackGuarantee` and anything else in the thread information block
  stay with the thread.
- **ThreadSanitizer.** Each switch is announced to it, synchronizing, so what
  the switching side wrote happens before what the resumed side reads,
  whichever thread it runs on.

## Not done

- A coroutine cannot be unwound past a panic, as Zig has no unwinding.
- Valgrind is told of every stack made usable, and CI runs no test under it.
- NetBSD is compiled only, and x86_64 macOS compiled and linked: CI runs the
  tests on neither.
- Shadow stacks are tested where the processor and kernel have them (the
  test turns one on for a thread); the Mac has neither.
