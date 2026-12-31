const std = @import("std");
const Scheduler = @import("scheduler.zig").Scheduler;

test {
    _ = @import("mailbox_test.zig");
}

const Gate = struct {
    entered: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    fn hold(self: *Gate, io: std.Io) void {
        self.entered.set(io);
        self.release.waitUncancelable(io);
    }
};
fn mark(event: *std.Io.Event, io: std.Io) void {
    event.set(io);
}

test "background saturation reserves a fiber and queue space for foreground" {
    var backend: std.Io.Evented = undefined;
    try backend.init(std.testing.allocator, .{ .thread_limit = 0 });
    defer backend.deinit();
    const io = backend.io();
    var s: Scheduler = undefined;
    s.init(io, .{
        .in_flight = 3,
        .general = 2,
        .waiting = 4,
        .background_waiting = 3,
    });
    defer s.finish();
    var blockers: [3]Gate = .{ .{}, .{}, .{} };
    var queued: [4]std.Io.Event = .{ .unset, .unset, .unset, .unset };
    defer for (&blockers) |*g| g.release.set(io);
    for (blockers[0..2]) |*g| {
        try s.submit(.background, Gate.hold, .{ g, io });
        g.entered.waitUncancelable(io);
    }
    for (queued[0..3]) |*e| try s.submit(.background, mark, .{ e, io });
    try std.testing.expectError(
        error.QueueFull,
        s.submit(.background, mark, .{ &queued[0], io }),
    );
    try s.submit(.foreground, Gate.hold, .{ &blockers[2], io });
    blockers[2].entered.waitUncancelable(io);
    try s.submit(.foreground, mark, .{ &queued[3], io });
    try std.testing.expectError(
        error.QueueFull,
        s.submit(.foreground, mark, .{ &queued[3], io }),
    );
    blockers[2].release.set(io);
    queued[3].waitUncancelable(io);
    for (queued[0..3]) |*e| try std.testing.expect(!e.isSet());
    blockers[0].release.set(io);
    for (queued[0..3]) |*e| e.waitUncancelable(io);
}

const Record = struct {
    ids: [12]usize = undefined,
    len: usize = 0,
    fn add(self: *Record, id: usize) void {
        self.ids[self.len] = id;
        self.len += 1;
    }
};
test "contested dispatch is FIFO per class with bounded foreground preference" {
    var backend: std.Io.Evented = undefined;
    try backend.init(std.testing.allocator, .{ .thread_limit = 0 });
    defer backend.deinit();
    const io = backend.io();
    var s: Scheduler = undefined;
    s.init(io, .{
        .in_flight = 1,
        .general = 1,
        .waiting = 16,
        .background_waiting = 15,
    });
    var first: Gate = .{};
    var log: Record = .{};
    {
        defer s.finish();
        defer first.release.set(io);
        try s.submit(.foreground, Gate.hold, .{ &first, io });
        first.entered.waitUncancelable(io);
        for (10..12) |i| try s.submit(.background, Record.add, .{ &log, i });
        for (0..10) |i| try s.submit(.foreground, Record.add, .{ &log, i });
    }
    try std.testing.expectEqualSlices(
        usize,
        &.{ 0, 1, 2, 3, 4, 5, 6, 7, 10, 8, 9, 11 },
        log.ids[0..log.len],
    );
}
