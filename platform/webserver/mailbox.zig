const std = @import("std");
const h = @import("common.zig");
const Box = h.abi.RocBox;
const Send = h.abi.MailboxSend_boxedResult;
const Receive = h.abi.MailboxReceive_boxedResult;
const Next = h.abi.ClosedOrMessageOrWake;
const Queue = @import("mailbox_queue.zig").MailboxQueue(Box);

// The event loop is single-threaded, but a blocked send or receive can outlive close.
var mailboxes: std.AutoHashMapUnmanaged(u64, *Mailbox) = .empty;
var next_id: u64 = 0;

const Mailbox = struct {
    queue: Queue,
    users: usize = 0,

    fn acquire(id: u64) ?*Mailbox {
        const box = mailboxes.get(id) orelse return null;
        box.users += 1;
        return box;
    }

    fn release(box: *Mailbox, id: u64) void {
        box.users -= 1;
        if (box.users != 0 or !box.queue.drained()) return;
        _ = mailboxes.remove(id);
        box.queue.deinit(h.io);
        h.A.destroy(box);
    }
};

export fn roc_mailbox_new() u64 {
    const box = h.A.create(Mailbox) catch @panic("out of memory");
    box.* = .{ .queue = undefined };
    box.queue.init();
    next_id += 1;
    mailboxes.put(h.A, next_id, box) catch @panic("out of memory");
    return next_id;
}

export fn roc_mailbox_send(id: u64, message: Box) Send {
    const box = Mailbox.acquire(id) orelse return h.fail(Send, message);
    defer box.release(id);
    box.queue.send(h.io, message) catch return h.fail(Send, message);
    return h.ok(Send, .{});
}

export fn roc_mailbox_receive(id: u64) Receive {
    const box = Mailbox.acquire(id) orelse return h.fail(Receive, .{});
    defer box.release(id);
    return switch (box.queue.next(h.io, false)) {
        .message => |message| h.ok(Receive, message),
        .closed => h.fail(Receive, .{}),
        .wake => unreachable,
    };
}

export fn roc_mailbox_notify(id: u64) void {
    const box = mailboxes.get(id) orelse return;
    box.queue.notify();
}

export fn roc_mailbox_next(id: u64) Next {
    const box = Mailbox.acquire(id) orelse return .{ .tag = .Closed, .payload = .{ .closed = .{} } };
    defer box.release(id);
    return switch (box.queue.next(h.io, true)) {
        .wake => .{ .tag = .Wake, .payload = .{ .wake = .{} } },
        .message => |message| .{ .tag = .Message, .payload = .{ .message = message } },
        .closed => .{ .tag = .Closed, .payload = .{ .closed = .{} } },
    };
}

export fn roc_mailbox_close(id: u64) void {
    const box = Mailbox.acquire(id) orelse return;
    defer box.release(id);
    box.queue.close(h.io);
}
