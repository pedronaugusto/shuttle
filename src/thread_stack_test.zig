//! Linux's text of a process's mappings, read in pieces of every length and
//! on any bytes, on every system.
const builtin = @import("builtin");
const std = @import("std");
const shakedown = @import("shakedown");
const thread_stack = @import("thread_stack.zig");
const trace = @import("trace.zig");
const Mapping = thread_stack.Mapping;
const Search = thread_stack.Search;

/// As proc_pid_maps(5) shows them.
const maps =
    \\00400000-00452000 r-xp 00000000 08:02 173521      /usr/bin/dbus-daemon
    \\00e03000-00e24000 rw-p 00000000 00:00 0           [heap]
    \\7f2c60000000-7f2c60021000 rw-p 00000000 00:00 0 
    \\7f2c65ffe000-7f2c65fff000 ---p 00000000 00:00 0 
    \\7f2c65fff000-7f2c667ff000 rw-p 00000000 00:00 0           [stack:5]
    \\7fffb2c0d000-7fffb2c2e000 rw-p 00000000 00:00 0           [stack]
    \\7fffb2d48000-7fffb2d49000 r-xp 00000000 00:00 0           [vdso]
    \\
;

fn find(text: []const u8, piece: usize, wanted: Search.Wanted) ?Mapping {
    var search: Search = .{ .wanted = wanted };
    var rest = text;
    while (rest.len > 0) {
        const n = @min(piece, rest.len);
        search.feed(rest[0..n]);
        rest = rest[n..];
    }
    return search.found;
}

test "a mapping is found by an address in it or as the main thread's stack, however the text is cut" {
    for (1..maps.len + 1) |piece| {
        try std.testing.expectEqual(Mapping{ .low = 0x7fffb2c0d000, .high = 0x7fffb2c2e000, .below = 0x7f2c667ff000 }, find(maps, piece, .main_stack).?);
        try std.testing.expectEqual(Mapping{ .low = 0x7f2c65fff000, .high = 0x7f2c667ff000, .below = 0x7f2c65fff000 }, find(maps, piece, .{ .address = 0x7f2c667fe123 }).?);
    }
    // A mapping holds its first byte and not the one past its last.
    try std.testing.expectEqual(@as(usize, 0), find(maps, 7, .{ .address = 0x400000 }).?.below);
    try std.testing.expectEqual(null, find(maps, 7, .{ .address = 0x452000 }));
    try std.testing.expectEqual(null, find(maps, 7, .{ .address = 0x3fffff }));
}

test "a text without the mapping, or cut before its line ends, has none" {
    try std.testing.expectEqual(null, find("", 1, .main_stack));
    try std.testing.expectEqual(null, find("\n\n\n", 1, .main_stack));
    try std.testing.expectEqual(null, find("[stack]\n", 3, .main_stack));
    try std.testing.expectEqual(null, find("7fffb2c0d000-7fffb2c2e000 rw-p 00000000 00:00 0 [stack]", 5, .main_stack));
}

test "the main thread's stack grows to its limit, and not within 256 pages of the mapping below" {
    const m: Mapping = .{ .low = 0x7ff0_0000, .high = 0x8000_0000, .below = 0x1000_0000 };
    try std.testing.expectEqual(thread_stack.Bounds{ .low = 0x7f80_0000, .high = 0x8000_0000 }, m.grown(0x80_0000, 4096));
    // No limit: as far as the mapping below lets it.
    try std.testing.expectEqual(@as(usize, 0x1010_0000), m.grown(std.math.maxInt(usize), 4096).low);
    // A limit lowered since: what it has grown to is its own still.
    try std.testing.expectEqual(m.low, m.grown(4096, 4096).low);
    try std.testing.expectEqual(m.low, (Mapping{ .low = m.low, .high = m.high, .below = m.low }).grown(0x80_0000, 4096).low);
}

test "this thread's own stack holds the code that asks" {
    if (!thread_stack.known) return error.SkipZigTest;
    const own = thread_stack.own() orelse return error.NotKnown;
    try std.testing.expect(own.contains(trace.stackPointer()));
    try std.testing.expectEqual(own, thread_stack.own().?);
}

test "any bytes are read as mappings or as nothing" {
    const Property = struct {
        fn answers(_: void, case: *shakedown.Case) !void {
            const s = case.source;
            var text: [96]u8 = undefined;
            // Mostly what a line is made of, so that lines come out.
            for (&text) |*byte| byte.* = if (shakedown.gen.intRange(s, u8, 0, 9) == 0) shakedown.gen.int(s, u8) else "0f-- \n"[shakedown.gen.intRange(s, usize, 0, 5)];
            const address = shakedown.gen.intRange(s, usize, 0, 0xffff);
            const piece = shakedown.gen.intRange(s, usize, 1, text.len);
            const found = find(&text, piece, .{ .address = address });
            try std.testing.expectEqual(find(&text, text.len, .{ .address = address }), found);
            const mapping = found orelse return;
            try std.testing.expect(address >= mapping.low and address < mapping.high);
            case.reached("a mapping");
        }
    };
    try shakedown.check(std.testing.allocator, {}, Property.answers, .{ .cases = 2000, .seed = 0x57ac, .reach = &.{"a mapping"} });
}
