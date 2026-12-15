const std = @import("std");
const linux = std.os.linux;
const h = @import("common.zig");
const Box = h.abi.RocBox;
const Cast = h.abi.MailboxCast_boxedResult;
const Receive = h.abi.MailboxReceive_boxedResult;

// The event loop is single-threaded, but a blocked cast or receive can outlive close.
var mailboxes: std.AutoHashMapUnmanaged(u64, *Mailbox) = .empty;
var next_id: u64 = 0;

const Mailbox = struct {
    buffer: [64]Box = undefined,
    queue: std.Io.Queue(Box) = undefined,
    wakeup: ?std.Io.File = null,
    users: usize = 0,

    fn acquire(id: u64) ?*Mailbox {
        const box = mailboxes.get(id) orelse return null;
        box.users += 1;
        return box;
    }

    fn release(box: *Mailbox, id: u64) void {
        box.users -= 1;
        const queue = &box.queue.type_erased;
        if (box.users != 0 or !queue.closed or queue.len != 0) return;
        _ = mailboxes.remove(id);
        if (box.wakeup) |file| file.close(h.io);
        h.A.destroy(box);
    }

    // Blocking Queue.get sometimes stays asleep across REPL compilation on io_uring.
    fn wait(box: *Mailbox) void {
        if (box.wakeup == null) {
            const fd = linux.eventfd(0, linux.EFD.CLOEXEC);
            if (linux.errno(fd) != .SUCCESS) @panic("cannot open mailbox eventfd");
            box.wakeup = .{ .handle = @intCast(fd), .flags = .{ .nonblocking = false } };
        }
        var count: [8]u8 = undefined;
        _ = box.wakeup.?.readStreaming(h.io, &.{&count}) catch @panic("mailbox wait failed");
    }

    fn notify(box: *Mailbox) void {
        const file = box.wakeup orelse return;
        const one: u64 = 1;
        while (true) {
            const n = linux.write(file.handle, std.mem.asBytes(&one), @sizeOf(u64));
            if (n == @sizeOf(u64)) return;
            if (linux.errno(n) != .INTR) @panic("mailbox wakeup failed");
        }
    }
};

export fn roc_mailbox_new() u64 {
    const box = h.A.create(Mailbox) catch @panic("out of memory");
    box.* = .{};
    box.queue = .init(&box.buffer);
    next_id += 1;
    mailboxes.put(h.A, next_id, box) catch @panic("out of memory");
    return next_id;
}

export fn roc_mailbox_cast(id: u64, message: Box) Cast {
    const box = Mailbox.acquire(id) orelse return h.fail(Cast, message);
    defer box.release(id);
    box.queue.putOneUncancelable(h.io, message) catch return h.fail(Cast, message);
    box.notify();
    return h.ok(Cast, .{});
}

export fn roc_mailbox_receive(id: u64) Receive {
    const box = Mailbox.acquire(id) orelse return h.fail(Receive, .{});
    defer box.release(id);
    var messages: [1]Box = undefined;
    while (true) {
        const n = box.queue.getUncancelable(h.io, &messages, 0) catch return h.fail(Receive, .{});
        if (n != 0) return h.ok(Receive, messages[0]);
        box.wait();
    }
}

export fn roc_mailbox_close(id: u64) void {
    const box = Mailbox.acquire(id) orelse return;
    defer box.release(id);
    box.queue.close(h.io);
    box.notify();
}
