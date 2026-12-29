//! A coroutine: a function on a stack of its own that yields values to the
//! code that runs it and is given values back, until it returns.
//!
//! `Coroutine(Input, Yield, Return)` runs a body `fn (*Yielder, Input,
//! args...) Return`. `next(input)` runs it until it yields or returns: the
//! first input is the body's parameter, each later one what `yield` returns.
//! The coroutine's state and the body's arguments live at the top of its
//! stack, so making one allocates nothing.
//!
//! A panic in the body is handed to the code that ran it, when the program
//! installs `shuttle.panic`: `next` panics there with it, and `tryNext`
//! returns `error.Panicked`. Ending a suspended coroutine cancels it: its
//! `yield` returns `error.Canceled`, so the body's `try` unwinds it through
//! its defers, as an error does.
const std = @import("std");
const aegis = @import("aegis");
const Context = @import("Context.zig");
const Stack = @import("Stack.zig");
const Panic = @import("Panic.zig");
const trace = @import("trace.zig");

pub const State = enum(u8) {
    /// Made, never run.
    fresh,
    running,
    /// Yielded, waiting for its next input.
    suspended,
    returned,
    /// Panicked: it runs no more, and its stack was not unwound.
    panicked,
};

/// What moves a coroutine from one state to the next.
pub const Step = enum { run, yield, @"return", panic };

/// How a coroutine lives: run from fresh or suspended, and from running
/// suspended again, returned or panicked, which it stays.
const Life = aegis.state.Machine(State, Step, .{ .initial = .fresh, .terminal = &.{ .returned, .panicked }, .edges = &.{
    .{ .from = .fresh, .on = .run, .to = .running },
    .{ .from = .suspended, .on = .run, .to = .running },
    .{ .from = .running, .on = .yield, .to = .suspended },
    .{ .from = .running, .on = .@"return", .to = .returned },
    .{ .from = .running, .on = .panic, .to = .panicked },
} });

/// What every coroutine has, whatever it carries: what the panic handler
/// and the segfault handler read.
pub const Core = struct {
    context: Context,
    /// The stack the coroutine runs on, below its state.
    stack: Stack,
    /// Whoever runs the coroutine, saved while it runs.
    caller: Context = .{},
    life: Life.Runtime(void) = .init({}),
    /// Set by `deinit` on a suspended coroutine: `yield` fails from then on.
    canceling: bool = false,
    panic: Panic = .{},

    /// Runs the coroutine until it yields, returns or panics.
    fn enter(c: *Core) error{Panicked}!void {
        _ = c.life.step(.run) catch aegis.assert.never("only a fresh or suspended coroutine is run");
        // The switch makes `c` what this thread runs inside (its context
        // names it), and the one back installs the caller's again, on
        // whichever thread the caller resumes.
        _ = Context.switchTo(&c.caller, &c.context, Context.Nothing, null);
        if (c.state() == .panicked) return error.Panicked;
    }

    /// Where the coroutine is in its life.
    pub fn state(c: *const Core) State {
        return c.life.current();
    }

    /// Back to whoever runs the coroutine, by `step`.
    fn leave(c: *Core, step: Step) void {
        _ = c.life.step(step) catch aegis.assert.never("only the running coroutine leaves");
        _ = Context.switchTo(&c.context, &c.caller, Context.Nothing, null);
    }

    /// The panic handler's way out of a panicking coroutine, which never
    /// runs again.
    pub fn abandon(c: *Core) noreturn {
        c.leave(.panic);
        aegis.assert.never("nothing switches back to a panicked coroutine");
    }
};

/// The coroutine whose code runs `c`, where one's does: its code is saved in
/// `c.caller` while `c` runs.
pub fn outside(c: *const Core) ?*Core {
    const outer = named(c.caller.inside) orelse return null;
    return if (outer.stack.contains(c.caller.stackPointer())) outer else null;
}

/// The coroutine this thread runs, when the code asking runs on its stack.
pub fn current() ?*Core {
    const c = running() orelse return null;
    if (!c.stack.contains(trace.stackPointer())) return null;
    return c;
}

/// The coroutine this thread runs, wherever the code asking runs: a signal
/// handler on its own stack included.
///
/// What a thread runs inside moves with the context through every switch
/// (`Context.inside`): a coroutine whose code a runtime suspended inside an
/// `Io` call and resumed on another thread is the running coroutine there.
pub fn running() ?*Core {
    return named(Context.runningInside());
}

/// The running coroutine a context's `inside` names, if any.
fn named(context: ?*Context) ?*Core {
    const inside = context orelse return null;
    // Only a coroutine's own context names anything, and it names itself.
    // `inside` is set only by a coroutine's start, to its own context, and a switch only moves what contexts hold
    const c: *Core = @alignCast(@fieldParentPtr("context", inside));
    return if (c.state() == .running) c else null;
}

/// A coroutine whose body is given `Input`s, yields `Yield`s and ends with a
/// `Return`: `next` runs it to its next yield. One value of the type is one
/// running body, on the stack it is made on.
pub fn Coroutine(comptime Input: type, comptime Yield: type, comptime Return: type) type {
    return struct {
        const Self = @This();

        core: Core,
        value: Value,
        /// The stack's top before the coroutine took its share of it.
        top: usize,
        /// What the body is handed.
        yielder: Yielder,

        /// Tagged in every build: with types of no size a bare union has one
        /// possible value, which the compiler takes `input` to be for good.
        const Value = union(enum) { input: Input, yielded: Yield, returned: Return };

        pub const Result = union(enum) { yielded: Yield, returned: Return };

        /// The body's handle on its coroutine.
        pub const Yielder = struct {
            /// Private: the coroutine the body runs in.
            coroutine: *Self,

            /// Hands `value` to the code running the coroutine and waits for
            /// the next input. `error.Canceled` when the coroutine is being
            /// ended: the body should return, and from then on every
            /// `yield` fails at once.
            pub fn yield(y: *Yielder, value: Yield) error{Canceled}!Input {
                const self = y.coroutine;
                if (self.core.canceling) return error.Canceled;
                self.value = .{ .yielded = value };
                self.core.leave(.yield);
                if (self.core.canceling) return error.Canceled;
                return self.value.input;
            }
        };

        pub const InitError = Stack.ReachError;

        /// A coroutine that runs `body(yielder, input, args...)` on
        /// `stack` from its first `next`. Its state and `args` take the top
        /// of the stack. `deinit` gives the stack back.
        pub fn init(stack: Stack, comptime body: anytype, args: anytype) InitError!*Self {
            const Args = @TypeOf(args);
            comptime check(@TypeOf(body), Args);
            // The coroutine and the body's arguments, together at the top of
            // the stack: what the entry is handed.
            const Frame = struct { co: Self, args: Args };
            var s = stack;
            const top = s.top;
            const frame = try s.carve(Frame);
            frame.args = args;
            const self = &frame.co;
            const entry = struct {
                fn start(f: *Frame, _: ?Context.Nothing) callconv(.c) noreturn {
                    const co = &f.co;
                    // Read before the result is written over it.
                    const input = co.value.input;
                    const result = @call(.auto, body, .{ &co.yielder, input } ++ f.args);
                    co.value = .{ .returned = result };
                    co.core.leave(.@"return");
                    aegis.assert.never("nothing switches back to a returned coroutine");
                }
            }.start;
            self.* = .{
                .core = .{ .context = try Context.initUnder(&s, *Frame, Context.Nothing, entry, frame, &self.core.caller), .stack = s },
                .value = undefined,
                .top = top,
                .yielder = .{ .coroutine = self },
            };
            // The code on the coroutine's context is the coroutine's.
            self.core.context.inside = &self.core.context;
            return self;
        }

        fn check(comptime Body: type, comptime Args: type) void {
            const info = @typeInfo(Body).@"fn";
            if (info.param_types.len < 2 or info.param_types[0] != *Yielder or info.param_types[1] != Input)
                @compileError("a coroutine's body takes *Yielder and its input first, then the arguments");
            if (info.param_types.len - 2 != @typeInfo(Args).@"struct".field_names.len) @compileError("the arguments do not match the body's parameters");
        }

        /// Runs the coroutine until it yields or returns, with `input` as
        /// its first parameter or what its `yield` returns. If it panics,
        /// panics here with its panic.
        pub fn next(self: *Self, input: Input) Result {
            return self.tryNext(input) catch self.core.panic.raise();
        }

        /// As `next`, but a panic in the coroutine is `error.Panicked`, and
        /// `panicked` describes it. The coroutine is then finished, its stack
        /// not unwound: what it held is held still.
        pub fn tryNext(self: *Self, input: Input) error{Panicked}!Result {
            aegis.assert.invariant(self.core.state() == .fresh or self.core.state() == .suspended, "self.core.state() == .fresh or self.core.state() == .suspended");
            self.value = .{ .input = input };
            try self.core.enter();
            return switch (self.core.state()) {
                .suspended => .{ .yielded = self.value.yielded },
                .returned => .{ .returned = self.value.returned },
                else => aegis.assert.never("a coroutine is left once its body yielded, returned or panicked"),
            };
        }

        pub fn state(self: *const Self) State {
            return self.core.state();
        }

        /// Whether the coroutine has returned or panicked.
        pub fn done(self: *const Self) bool {
            return self.core.state() == .returned or self.core.state() == .panicked;
        }

        /// The panic that ended the coroutine, if one did.
        pub fn panicked(self: *const Self) ?*const Panic {
            return if (self.core.state() == .panicked) &self.core.panic else null;
        }

        /// Ends the coroutine and gives back its stack. A suspended one is
        /// canceled first: it runs until its body returns, every `yield`
        /// failing with `error.Canceled`. A panic while it is canceled
        /// panics here.
        pub fn deinit(self: *Self) Stack {
            if (self.core.state() == .suspended) {
                self.core.canceling = true;
                self.value = .{ .input = undefined };
                self.core.enter() catch self.core.panic.raise();
                aegis.assert.invariant(self.core.state() == .returned, "self.core.state() == .returned");
            }
            aegis.assert.invariant(self.core.state() != .running, "self.core.state() != .running");
            const top = self.top;
            var s = self.core.stack;
            self.core.context.deinit(&s);
            s.top = top;
            return s;
        }
    };
}

/// Calls `function` with `args` on `stack` and returns what it returns, as a
/// call does: this code waits meanwhile, on the stack it is on. For a
/// function that needs more stack than is left here (`shuttle.remaining`),
/// or whose depth is not trusted with this one.
///
/// What a call gives the function it has: `args` by value, this thread and
/// its thread-locals, and the task it is part of, so an `Io` call in it is
/// canceled as one here is, and a coroutine whose code this is may yield
/// from in there. Its errors come out of here beside those of making its
/// first frame, `error.StackTooSmall` and `error.SystemResources`, which say
/// nothing ran; a function with errors of those names is told apart from
/// them only by what it writes.
///
/// It runs as a coroutine that does not yield. So a trace taken in it goes on
/// into this code (`shuttle.backtrace`), and with `shuttle.handleSegfault`
/// installed an overflow of `stack` is named, where it has a guard. With
/// `shuttle.panic` installed a panic in it is raised again here, its own trace
/// printed first; `stack` then stays as the panic left it, what was held there
/// held still. Without `shuttle.panic` the program's handler takes the panic
/// where it is.
///
/// Nothing else may run on `stack` until this returns; then it is as it was
/// and may be used again.
pub fn onStack(stack: *Stack, comptime function: anytype, args: anytype) OnStack(@TypeOf(@call(.auto, function, args))) {
    const Args = @TypeOf(args);
    const Return = @TypeOf(@call(.auto, function, args));
    const Call = Coroutine(void, void, Return);
    const body = struct {
        fn run(_: *Call.Yielder, _: void, a: Args) Return {
            return @call(.auto, function, a);
        }
    }.run;
    const call = try Call.init(stack.*, body, .{args});
    const result = call.next({}).returned;
    stack.* = call.deinit();
    return result;
}

/// What `onStack` returns for a function that returns `Return`: the
/// function's errors and those of making its first frame, in one set.
pub fn OnStack(comptime Return: type) type {
    return switch (@typeInfo(Return)) {
        .error_union => |e| (Stack.ReachError || e.error_set)!e.payload,
        .noreturn => @compileError("onStack calls a function that returns: one that does not is a context's entry"),
        else => Stack.ReachError!Return,
    };
}

/// The panic handler that hands a coroutine's panic to the code that ran
/// it. Elsewhere it is std's, after the traces of the coroutines a panic
/// came up through.
pub fn handlePanic(msg: []const u8, first_trace_address: ?usize) noreturn {
    @branchHint(.cold);
    const cause = Panic.takeRaising();
    if (current()) |c| {
        const s = c.stack;
        // As std's handler starts its trace: at the panic, not in here.
        c.panic.record(msg, first_trace_address orelse @returnAddress(), cause, s.bottom, s.top);
        c.abandon();
    }
    // Traces that cannot be written leave std's handler to say the rest.
    if (cause) |p| p.describe() catch std.debug.defaultPanic(msg, first_trace_address);
    std.debug.defaultPanic(msg, first_trace_address);
}
