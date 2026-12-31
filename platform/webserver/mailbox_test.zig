const std = @import("std");
const Queue = @import("mailbox_queue.zig").MailboxQueue(usize);
fn expectEqual(expected: Queue.Next, actual: Queue.Next) !void {
    try std.testing.expectEqual(expected, actual);
}

fn read(queue: *Queue, io: std.Io, entered: *std.Io.Event, take_wake: bool) Queue.Next {
    entered.set(io);
    return if (take_wake) queue.next(io, true) else queue.next(io, false);
}

test "mailbox wake is coalesced, beats a full FIFO, and can re-arm" {
    var backend: std.Io.Evented = undefined;
    try backend.init(std.testing.allocator, .{ .thread_limit = 0 });
    defer backend.deinit();
    const io = backend.io();
    var queue: Queue = undefined;
    queue.init();
    defer queue.deinit(io);

    for (0..64) |i| try queue.send(io, i);
    queue.notify();
    queue.notify();
    try expectEqual(.wake, queue.next(io, true));
    try expectEqual(.{ .message = 0 }, queue.next(io, true));
    queue.notify();
    queue.notify();
    try expectEqual(.wake, queue.next(io, true));
    queue.close(io);
    for (1..64) |i| try expectEqual(.{ .message = i }, queue.next(io, true));
    try expectEqual(.closed, queue.next(io, true));
}

test "mailbox notify wakes a blocked next and outranks a concurrent send" {
    var backend: std.Io.Evented = undefined;
    try backend.init(std.testing.allocator, .{ .thread_limit = 0 });
    defer backend.deinit();
    const io = backend.io();
    var queue: Queue = undefined;
    queue.init();
    defer queue.deinit(io);

    var entered: std.Io.Event = .unset;
    var waiting = try io.concurrent(read, .{ &queue, io, &entered, true });
    entered.waitUncancelable(io);
    queue.notify();
    try expectEqual(.wake, waiting.await(io));

    entered = .unset;
    waiting = try io.concurrent(read, .{ &queue, io, &entered, true });
    entered.waitUncancelable(io);
    try queue.send(io, 17);
    queue.notify();
    try expectEqual(.wake, waiting.await(io));
    try expectEqual(.{ .message = 17 }, queue.next(io, true));

    entered = .unset;
    waiting = try io.concurrent(read, .{ &queue, io, &entered, true });
    entered.waitUncancelable(io);
    queue.close(io);
    try expectEqual(.closed, waiting.await(io));
}

test "closed mailbox coalesces priority wakes until the FIFO drains" {
    var backend: std.Io.Evented = undefined;
    try backend.init(std.testing.allocator, .{ .thread_limit = 0 });
    defer backend.deinit();
    const io = backend.io();
    var queue: Queue = undefined;
    queue.init();
    defer queue.deinit(io);

    queue.notify();
    for (23..26) |i| try queue.send(io, i);
    queue.close(io);
    try std.testing.expectError(error.Closed, queue.send(io, 42));
    for (23..26) |i| {
        try expectEqual(.wake, queue.next(io, true));
        try expectEqual(.{ .message = i }, queue.next(io, true));
        queue.notify();
        queue.notify();
    }
    try expectEqual(.closed, queue.next(io, true));
}

test "ordinary mailbox receive delivers only messages and closed" {
    var backend: std.Io.Evented = undefined;
    try backend.init(std.testing.allocator, .{ .thread_limit = 0 });
    defer backend.deinit();
    const io = backend.io();
    var queue: Queue = undefined;
    queue.init();
    defer queue.deinit(io);

    var entered: std.Io.Event = .unset;
    var waiting = try io.concurrent(read, .{ &queue, io, &entered, false });
    entered.waitUncancelable(io);
    queue.notify();
    try queue.send(io, 51);
    try expectEqual(.{ .message = 51 }, waiting.await(io));
    try queue.send(io, 52);
    queue.close(io);
    try expectEqual(.{ .message = 52 }, queue.next(io, false));
    try expectEqual(.closed, queue.next(io, false));
    try std.testing.expect(queue.drained());
}
