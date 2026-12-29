# shuttle

shuttle runs code on stacks of its own, in Zig: contexts that switch to one
another, the stacks they run on, and coroutines and generators on top. A
switch keeps what a call keeps, register class by register class, the
floating-point control state included, on x86_64 (System V and Windows),
aarch64 (Linux, Apple and Windows) and riscv64. It is for any program that
wants stackful contexts: a fiber job system, a task scheduler, a generator
over a recursive walk.

## Install

Requires Zig 0.17.1. Fetch with
`zig fetch --save "git+https://github.com/pedronaugusto/shuttle#v0.7.0"`, then
take the `shuttle` module through `b.dependency` and add it to your executable's
imports. At run time shuttle depends on std and on aegis, a std-only library of
checked types. See [the design](docs/design.md) for how a switch works, what
each layer owns and what moving a context between threads asks of its code.

## Stability

shuttle is 0.x and tracks Zig 0.17.x. A breaking change comes only in a minor release
(0.5 to 0.6), with a CHANGELOG entry saying what changed and what to write instead; a
patch release never breaks.

## Usage

A coroutine is given a value each time it runs and hands one back each time
it yields, until it returns. Its state and its arguments live at the top of
its stack, so making one allocates nothing:

<!-- BEGIN GENERATED zig build docs -- usage -->
```zig
const shuttle = @import("shuttle");

/// Sums what it is given, handing back the running total, until it is
/// given zero.
const Sum = shuttle.Coroutine(u32, u64, error{Canceled}!u64);

fn sum(y: *Sum.Yielder, first: u32) error{Canceled}!u64 {
    var total: u64 = first;
    while (true) {
        const n = try y.yield(total); // back to whoever runs it, with total
        if (n == 0) return total;
        total += n;
    }
}

fn coroutine() !void {
    const stack = try shuttle.Stack.init(.{ .size = .fromRaw(64 * 1024) });
    const co = try Sum.init(stack, sum, .{});
    std.debug.assert(co.next(5).yielded == 5); // the first input is sum's parameter
    std.debug.assert(co.next(7).yielded == 12); // later ones are what yield returns
    std.debug.assert(try co.next(0).returned == 12);
    var s = co.deinit(); // the stack back; a suspended coroutine is canceled first
    s.deinit();
}
```
<!-- END GENERATED -->

A generator only yields, and reads as an iterator:

<!-- BEGIN GENERATED zig build docs -- generator -->
```zig
const shuttle = @import("shuttle");

const Squares = shuttle.Generator(u64, error{});

fn squares(y: *Squares.Yielder, limit: u64) error{Canceled}!void {
    var i: u64 = 0;
    while (i * i < limit) : (i += 1) try y.yield(i * i);
}

fn generator() !void {
    var g = try Squares.init(try shuttle.Stack.init(.{ .size = .fromRaw(64 * 1024) }), squares, .{@as(u64, 50)});
    var total: u64 = 0;
    while (try g.next()) |square| total += square;
    std.debug.assert(total == 0 + 1 + 4 + 9 + 16 + 25 + 36 + 49);
    var s = g.deinit();
    s.deinit();
}
```
<!-- END GENERATED -->

Contexts are the layer beneath, for a scheduler of its own: any context
switches to any suspended one, with a message each way. A thread's own
context is `.{}`. A context is what a switch saves, 56 bytes, and 80 on
Windows; the stack it runs on stays its maker's:

<!-- BEGIN GENERATED zig build docs -- context -->
```zig
const shuttle = @import("shuttle");

var main_context: shuttle.Context = .{}; // a thread's own context needs no stack
var ping: shuttle.Context = undefined;

fn pinger(_: ?shuttle.Context.Nothing, message: ?*u64) callconv(.c) noreturn {
    var n = message.?;
    while (true) {
        n.* += 1;
        n = shuttle.switchTo(&ping, &main_context, *u64, n).?;
    }
}

fn context() !void {
    var stack = try shuttle.Stack.init(.{ .size = .fromRaw(64 * 1024) });
    defer stack.deinit();
    ping = try shuttle.Context.init(&stack, ?shuttle.Context.Nothing, *u64, pinger, null); // the stack stays yours
    defer ping.deinit(&stack);
    var n: u64 = 41;
    _ = shuttle.switchTo(&main_context, &ping, *u64, &n);
    std.debug.assert(n == 42);
}
```
<!-- END GENERATED -->

A job system takes its stacks from a `Pool` and switches with the handoff: a
context that parks itself is published by the context it switched to, once
its registers are saved, so another thread can take it at once. The queues
and the workers stay the caller's:

<!-- BEGIN GENERATED zig build docs -- jobs -->
```zig
const shuttle = @import("shuttle");

const Job = struct {
    context: shuttle.Context,
    stack: shuttle.Stack,
    /// Whoever switched to the job, to switch back to.
    worker: *shuttle.Context = undefined,
    done: bool = false,
    /// What the worker does once the job is off its stack.
    ending: shuttle.handoff.After = .{ .run = finished },
};

fn work(job: *Job) noreturn {
    // ... the job's work, parking with handoff.switchTo as it waits ...
    shuttle.handoff.switchTo(&job.context, job.worker, &job.ending);
    unreachable; // unreachable: a finished job is never switched to again
}

/// Runs on the worker once the job's registers are saved: from here on
/// another thread could take the job, or its stack could be given back.
fn finished(after: *shuttle.handoff.After, _: *shuttle.Context) void {
    const job: *Job = @fieldParentPtr("ending", after);
    job.done = true;
}

fn jobs() !void {
    const gpa = std.heap.page_allocator;
    var pool = try shuttle.Pool.init(gpa, .{ .classes = &.{
        .{ .size = .fromRaw(64 * 1024), .count = 128 },
        .{ .size = .fromRaw(1024 * 1024), .count = 8 },
    } });
    defer pool.deinit();
    var worker: shuttle.Context = .{};
    var job: Job = .{ .context = undefined, .stack = (try pool.take(.fromRaw(16 * 1024))).?, .worker = &worker };
    job.context = try shuttle.handoff.init(&job.stack, *Job, work, &job);
    shuttle.handoff.switchTo(&worker, &job.context, null);
    std.debug.assert(job.done);
    job.context.deinit(&job.stack);
    pool.give(job.stack);
}
```
<!-- END GENERATED -->

A stack may also be memory of your own, where address space cannot be
reserved or a program wants every byte placed. Nothing guards it: code that
runs off its end writes over what lies below it, so it is for code whose
depth is known:

<!-- BEGIN GENERATED zig build docs -- buffer -->
```zig
const shuttle = @import("shuttle");

var memory: [64 * 1024]u8 = undefined;

fn buffer() !void {
    const stack = try shuttle.Stack.initBuffer(&memory); // no guard: an overflow is not noticed
    const co = try Sum.init(stack, sum, .{});
    std.debug.assert(co.next(5).yielded == 5);
    std.debug.assert(try co.next(0).returned == 5);
    var s = co.deinit();
    s.deinit(); // the memory stays yours
}
```
<!-- END GENERATED -->

Code can ask how much of its stack is left, in a coroutine and on a thread's
own stack, so a recursion stops before it overflows:

<!-- BEGIN GENERATED zig build docs -- remaining -->
```zig
const shuttle = @import("shuttle");

/// How deep the recursion went: to `limit`, or as far as the stack allows.
fn depth(limit: usize) usize {
    if (limit == 0) return 0;
    if (shuttle.remaining()) |left| if (left.raw() < 16 * 1024) return 0;
    return 1 + depth(limit - 1);
}
```
<!-- END GENERATED -->

A function can be called on another stack: it returns its value or its error
as any call does, so a deep recursion goes on where there is room:

<!-- BEGIN GENERATED zig build docs -- on-stack -->
```zig
const shuttle = @import("shuttle");

const Tree = struct { left: ?*const Tree = null, right: ?*const Tree = null };

/// The height of a tree of any depth: where little stack is left, the walk
/// goes on on another.
fn height(tree: *const Tree) (shuttle.Stack.InitError || shuttle.Stack.ReachError)!usize {
    if (shuttle.remaining()) |left| if (left.raw() < 32 * 1024) {
        var stack = try shuttle.Stack.init(.{ .size = .fromRaw(1024 * 1024) });
        defer stack.deinit();
        return shuttle.onStack(&stack, height, .{tree});
    };
    const left = if (tree.left) |t| try height(t) else 0;
    const right = if (tree.right) |t| try height(t) else 0;
    return 1 + @max(left, right);
}
```
<!-- END GENERATED -->

A stack trace taken in a coroutine goes on into the code that runs it:

<!-- BEGIN GENERATED zig build docs -- backtrace -->
```zig
const shuttle = @import("shuttle");

const Traced = shuttle.Coroutine([]usize, []usize, error{Canceled}!void);

fn traceHere(y: *Traced.Yielder, into: []usize) error{Canceled}!void {
    _ = try y.yield(shuttle.backtrace(into)); // this function, then who runs it
}

fn traced() !void {
    const co = try Traced.init(try shuttle.Stack.init(.{ .size = .fromRaw(256 * 1024) }), traceHere, .{});
    var addresses: [32]usize = undefined;
    const trace = co.next(&addresses).yielded;
    // Print it here, on the thread's own stack, which has the room that takes:
    // std.debug.writeStackTrace(&.{ .return_addresses = trace, .skipped = .none }, terminal)
    std.debug.assert(trace.len <= addresses.len);
    var s = co.deinit();
    s.deinit();
}
```
<!-- END GENERATED -->

Outside Windows std's own traces, and a debugger that reads unwind tables, go
on there too. On Windows they end with the coroutine's stack.

A coroutine's panic is handed to the code that ran it, and a stack overflow
is named, once the program's root installs shuttle's handlers:

```zig
pub const panic = shuttle.panic;
pub const debug = struct {
    pub const handleSegfault = shuttle.handleSegfault;
};
```

## Design

A switch is a few instructions of inline assembly. They save the stack
pointer, the frame pointer, where to resume, the link register (aarch64,
riscv64) and the floating-point control state (MXCSR and the x87 control word,
FPCR, fcsr), and load the other context's. Every other register is declared
clobbered, so the compiler keeps what it needs across the switch the way it
does across a call: it saves only what is live there. A clobber counts only
by a name the compiler takes for the register on that CPU: the vector
registers are named `xmm`, `ymm` and `zmm`, since `zmm` alone means nothing
without AVX-512, whose mask registers have no such name and are the switch's
outputs instead, and the aarch64 link register is kept by the assembly itself,
not left to a clobber. On Windows a switch also moves the thread information
block's stack bounds to the stack it runs next, so the system grows that stack
through its guard page, raises its own stack overflow there, and walks it.

A new context starts in a trampoline whose unwind table says nothing called
it, under 64 zeroed bytes: debuggers, std's unwinder and shuttle's own traces
end at a context's first frame. A coroutine's says the code that runs it did,
and a trace goes on there. A stack is reserved address space with a
guard below it; on Windows its pages are committed as it grows. A `Pool`
reserves the address space of all its stacks at once, in size classes, makes
each usable with its own guard the first time it is handed out, and hands
them out and takes them back from any thread without allocating. ThreadSanitizer
is told about every context and every switch, and Valgrind about every stack.

A coroutine's panic cannot unwind it, as Zig unwinds nothing: the handler
records the message and the coroutine's trace and switches out of it for
good, and the code that ran it panics with it, or gets `error.Panicked`. Ending
a suspended coroutine cancels it: its `yield` fails with `error.Canceled`, so
its `try` unwinds it through its defers.

## API

| Call | Does |
|---|---|
| `Stack.init(.{ .size, .guard, .commit })`, `stack.deinit()` | A stack of its own: usable bytes, a guard below them, and on Windows what is committed at first |
| `Stack.initBuffer(memory)`, `stack.inBuffer()` | A stack in the caller's memory, with no guard: an overflow writes over what lies below it. `deinit` leaves the memory to its owner; whether a stack is one |
| `stack.carve(T)`, `stack.carveBytes(len, alignment)`, `stack.discard(keep_from)`, `stack.usable()` | Takes a `T`, or bytes of a size known only at run time, from the top for what lives as long as the stack; gives pages below a point back to the system; the usable bytes, for code that reads or fills a stack nothing runs on |
| `Pool.init(gpa, .{ .classes, .guard, .commit })`, `pool.deinit()` | Stacks in size classes, their address space reserved at once; each made usable the first time it is handed out |
| `pool.take(size)`, `pool.give(stack)` | The smallest class that fits and has a stack free, or null, or `error.SystemResources` when the system refused to make a fresh one usable; a stack back. Any thread |
| `pool.takeExactly(size)`, `pool.number(stack)`, `pool.stackOf(n)`, `pool.count()`, `pool.inUse()`, `pool.reached()`, `pool.sizes(out)` | Only the smallest class that fits; a stack's stable number among all the pool's, and the stack a number names, so a holder keeps only the number; how many it holds; how many are out; how many were ever handed out; each class's usable bytes |
| `Context.init(&stack, Arg, Message, entry, arg)`, `context.deinit(&stack)` | A context that runs `entry(arg, message)` on `stack` when first switched to, its switches carrying `Message`s (`Context.Nothing` when they carry none), and only them: a switch carrying another panics; ended, its stack free again |
| `Context.initUnder(&stack, Arg, Message, entry, arg, &resumer)` | As `init`, for a context always resumed by code that saves itself in `resumer`: a trace goes on from it into that code |
| `switchTo(from, to, Message, message)` | Saves the running context into `from`, runs `to`, and returns the message of the switch that resumes `from` |
| `context.trace(&stack, out)`, `context.traceFrom(&stack, first, out)`, `context.stackPointer()` | A context's return addresses to its first frame, running or suspended, from the caller or from a kept call site; where a suspended one's stack ends |
| `handoff.switchTo(from, to, after)`, `handoff.init(&stack, Arg, body, arg)` | A switch whose `after` (kept in the record of the work, found from it by `@fieldParentPtr`) runs on the side switched to once `from` is saved; a context switched to that way, running `body(arg)` |
| `Coroutine(Input, Yield, Return)` | `init(stack, body, args)`, `next(input)`, `tryNext(input)`, `state()`, `done()`, `panicked()`, `deinit()` |
| `Coroutine(...).Yielder.yield(value)` | Hands `value` to the code running the coroutine and returns its next input, or `error.Canceled` |
| `Generator(Yield, Error)` | `init(stack, body, args)`, `next()` (each value, then null or the body's error), `deinit()` |
| `Panic` | A coroutine's panic: `message()`, `returnAddresses()`, `cause`, `raise()` |
| `panic`, `handleSegfault` | The handlers a program's root installs |
| `overflow.diagnose(address, context)` | Whether a fault is a stack overflow, and on whose stack |
| `onStack(&stack, function, args)` | Calls `function` on `stack` and returns what it returns, with `error.StackTooSmall` and `error.SystemResources` beside its own errors. A cancel, a yield and a panic pass through it as through a call |
| `backtrace(out)`, `backtraceFrom(address, out)` | The running code's return addresses, through the coroutine it is in to the code that runs it, and on to the thread's first frame |
| `remaining()`, `stack.remaining()` | Bytes the running code has left of its stack: a coroutine's, or a thread's own on Linux, Darwin, Windows and (with libc) FreeBSD, else null; of the stack a context was made on, for its own code |
| `supported` | Whether shuttle switches contexts on this target |

## Scope

- No scheduler: queues, wait lists, worker threads and I/O are the caller's.
- No unwinding past a panic: Zig has none. A canceled coroutine unwinds
  through the errors its `yield` returns.
- No guard below a stack in the caller's memory, and no check that finds its
  overflow.
- On Windows only `backtrace` goes on from a coroutine into its caller: the
  system's unwinder, and std's and debuggers' on it, stop at the stack's bounds.
- No AddressSanitizer annotations: Zig has no AddressSanitizer.
- CET shadow stacks on Linux x86_64 with the LLVM backend: a stack made on a
  thread that has one gets its own. Not on Windows, which switches a
  thread's shadow stack only for its fibers, nor with Zig's own x86_64
  backend, which encodes none of the instructions. No arm64 Guarded Control
  Stack.
- Landing pads where a switch jumps (`endbr64`, `bti j`) and return-address
  signing (`pac-ret`) work as they are; not arm64e, whose pointers in memory
  are signed.
- No 32-bit targets.
- shuttle's contexts are not Win32 fibers: fiber local storage and
  `GetCurrentFiber` belong to the thread.

## Platforms

| | Linux | macOS | Windows | FreeBSD, NetBSD |
|---|---|---|---|---|
| x86_64 | tests run | compiled and linked | tests run | FreeBSD: tests run; NetBSD: compiled |
| aarch64 | tests run | tests run | tests run | |
| riscv64 | tests run, under QEMU | | | |

CI runs the tests on x86_64 Linux, aarch64 macOS and x86_64 Windows in Debug on
every landing, and every night in the release modes, on the other targets whose
tests run, and with ThreadSanitizer on x86_64 Linux. `bay test` in Debug or
ReleaseSafe runs the suite a second time in ReleaseFast without frame pointers.

## Built with

- [Zig](https://ziglang.org) 0.17.1 and its standard library, and
  [aegis](https://github.com/pedronaugusto/aegis) for checked sizes.
- [bay](https://github.com/pedronaugusto/bay) runs shuttle's development.
  [preflight](https://github.com/pedronaugusto/preflight) (the source checks,
  the tests and CI) and [shakedown](https://github.com/pedronaugusto/shakedown)
  (the properties and the benchmarks) are dev dependencies through bay, which a
  project that depends on shuttle never sees.

## Testing

`bay test` runs the suite, the fault program, the usage example and each
benchmark once. The switch is proven one register class at a time: the test's
own assembly holds a pattern in every register a call keeps (general, vector,
the frame pointer), calls into a switch to a context that overwrites every
register it can, and reads them back. A third test holds a floating-point
control state on each side and checks that each gets its own back. Others
check the values the compiler itself keeps in registers across a switch, in
general, vector and, where the CPU has AVX-512, mask registers.
Removing one class from the clobber list, or the control state from the
assembly, fails its test.

Contexts are run between threads, and a job system's core runs on four
workers, each job parking itself on the next worker's queue through the
handoff. Traces end at a context's first frame, std's unwinder included, and
go on from a coroutine's into the frames of the code that runs it.
Properties run random programs against a model (a pool's classes; coroutines
run, canceled and replaced in any order) on every run, and under `bay
properties --fuzz` they search further. The fault program installs shuttle's
handlers and checks, in child processes, that a coroutine's panic reaches the
code that ran it (caught, and through a coroutine that ran it in turn), that
a stack overflow is stopped by the guard and named, and that a stack no pool
made, a number past a pool's count and a switch back to a coroutine that
returned are panics in every mode.

`bay bench` times a switch and a handoff each way, a coroutine's `next` and
`yield`, a generator's value, and making a context on a stack of its own and
on a pool's, in ReleaseFast. Run from `zig-out/bench`, `shuttle-bench` prints
JSON lines; CI times nothing.

## Licence

MIT. See [LICENSE](LICENSE).
