//! Every test of shuttle, reached from here.
test {
    _ = @import("switch_test.zig");
    _ = @import("context_test.zig");
    _ = @import("handoff_test.zig");
    _ = @import("coroutine_test.zig");
    _ = @import("property_test.zig");
    _ = @import("shadow_test.zig");
    _ = @import("guard_test.zig");
    _ = @import("buffer_test.zig");
    _ = @import("backtrace_test.zig");
    _ = @import("on_stack_test.zig");
    _ = @import("running_test.zig");
    _ = @import("thread_stack_test.zig");
}
