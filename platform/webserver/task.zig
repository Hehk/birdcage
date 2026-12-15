const std = @import("std");
const h = @import("common.zig");
pub var jobs: @import("scheduler.zig").Scheduler = undefined;
const Callback = h.abi.RocErasedCallable;
const Result = h.abi.TaskRun_boxedResult;
fn rejection(e: error{ QueueFull, OutOfMemory, ConcurrencyUnavailable }) h.abi.TaskRun_boxedErr {
    return switch (e) {
        error.QueueFull => .queue_full,
        error.OutOfMemory => .out_of_memory,
        error.ConcurrencyUnavailable => .concurrency_unavailable,
    };
}
fn invoke(cb: Callback) void {
    h.abi.roc_deferred(cb);
}
export fn roc_task_run(cb: Callback) Result {
    jobs.submit(.background, invoke, .{cb}) catch |e| {
        h.abi.decrefErasedCallable(cb, &h.host);
        return h.fail(Result, rejection(e));
    };
    return h.ok(Result, .{});
}
export fn roc_defer(cb: Callback) void {
    const result = roc_task_run(cb);
    if (result.tag == .Err) {
        std.debug.print("Deferred task rejected: {t}\n", .{result.payload.err});
    }
}
const Slot = struct {
    ready: std.Io.Event = .unset,
    callback: Callback = null,
    fn run(slot: *Slot) void {
        defer h.A.destroy(slot);
        slot.ready.waitUncancelable(h.io);
        invoke(slot.callback);
    }
};
var slots: std.AutoHashMapUnmanaged(u64, *Slot) = .empty;
var next_slot: u64 = 0;
export fn roc_task_reserve() h.abi.TaskReserveResult {
    const R = h.abi.TaskReserveResult;
    const slot = h.A.create(Slot) catch return h.fail(R, .out_of_memory);
    slot.* = .{};
    const id = next_slot;
    slots.put(h.A, id, slot) catch {
        h.A.destroy(slot);
        return h.fail(R, .out_of_memory);
    };
    jobs.submit(.background, Slot.run, .{slot}) catch |err| {
        _ = slots.remove(id);
        h.A.destroy(slot);
        return h.fail(R, rejection(err));
    };
    next_slot += 1;
    return h.ok(R, id);
}
export fn roc_task_start(id: u64, cb: Callback) void {
    const entry = slots.fetchRemove(id) orelse {
        h.abi.decrefErasedCallable(cb, &h.host);
        return;
    };
    entry.value.callback = cb;
    entry.value.ready.set(h.io);
}

const Lock = struct { mutex: std.Io.Mutex = .init, users: usize = 0 };
var locks: std.StringHashMapUnmanaged(*Lock) = .empty;
export fn roc_task_exclusive(key: h.Str, cb: Callback) void {
    defer key.decref(&h.host);
    const item = locks.getOrPut(h.A, key.asSlice()) catch
        @panic("out of memory");
    if (!item.found_existing) {
        item.key_ptr.* = h.A.dupe(u8, key.asSlice()) catch
            @panic("out of memory");
        item.value_ptr.* = h.A.create(Lock) catch @panic("out of memory");
        item.value_ptr.*.* = .{};
    }
    const lock = item.value_ptr.*;
    lock.users += 1;
    lock.mutex.lockUncancelable(h.io);
    invoke(cb);
    lock.mutex.unlock(h.io);
    lock.users -= 1;
    if (lock.users == 0) {
        h.A.free(locks.fetchRemove(key.asSlice()).?.key);
        h.A.destroy(lock);
    }
}

const Reply = struct {
    message: h.Str = undefined,
    ready: std.Io.Event = .unset,
};
// A cast may outlive its sender. Only a waiting caller lends us a stack pointer.
const Envelope = struct { message: h.Str, reply: ?*Reply };
var buffer: [64]Envelope = undefined;
var mailbox = std.Io.Queue(Envelope).init(&buffer);
var current: ?*Reply = null;

// On this io_uring backend a blocking Queue.get can stay asleep across
// REPL compilation. Keep the data in the queue and wake the owner via a file.
var wakeup: ?std.Io.File = null;

fn notify() void {
    const file = wakeup orelse return;
    const one: u64 = 1;
    const linux = std.os.linux;
    while (true) {
        const n = linux.write(file.handle, std.mem.asBytes(&one), @sizeOf(u64));
        if (n == @sizeOf(u64)) return;
        if (linux.errno(n) != .INTR) @panic("mailbox wakeup failed");
    }
}

pub fn closeMailbox() void {
    mailbox.close(h.io);
    notify();
}

fn enqueue(message: h.Str, reply: ?*Reply) error{Closed}!void {
    errdefer message.decref(&h.host);
    try mailbox.putOneUncancelable(h.io, .{ .message = message, .reply = reply });
    notify();
}

export fn roc_task_cast(message: h.Str) h.abi.TaskCastResult {
    enqueue(message, null) catch return .err;
    return .ok;
}

export fn roc_task_call(message: h.Str) h.abi.TaskCallResult {
    var reply: Reply = .{};
    enqueue(message, &reply) catch return h.fail(h.abi.TaskCallResult, .{});
    reply.ready.waitUncancelable(h.io);
    return h.ok(h.abi.TaskCallResult, reply.message);
}

export fn roc_task_receive() h.abi.TaskReceiveResult {
    std.debug.assert(current == null);
    const R = h.abi.TaskReceiveResult;
    const linux = std.os.linux;
    if (wakeup == null) {
        const fd = linux.eventfd(0, linux.EFD.CLOEXEC);
        if (linux.errno(fd) != .SUCCESS) @panic("cannot open mailbox eventfd");
        wakeup = .{ .handle = @intCast(fd), .flags = .{ .nonblocking = false } };
    }
    var entries: [1]Envelope = undefined;
    while (true) {
        const n = mailbox.getUncancelable(h.io, &entries, 0) catch {
            wakeup.?.close(h.io);
            wakeup = null;
            return h.fail(R, .{});
        };
        if (n != 0) break;
        var count: [8]u8 = undefined;
        _ = wakeup.?.readStreaming(h.io, &.{&count}) catch @panic("mailbox wait failed");
    }
    current = entries[0].reply;
    return h.ok(R, h.abi.TaskReceiveOk{ .message = entries[0].message, .needs_reply = current != null });
}

export fn roc_task_reply(message: h.Str) void {
    const reply = current.?;
    current = null;
    reply.message = message;
    reply.ready.set(h.io);
}

export fn roc_task_sleep(ms: u64) void {
    const duration = std.Io.Duration.fromNanoseconds(
        @as(i96, ms) * std.time.ns_per_ms,
    );
    h.io.sleep(duration, .awake) catch unreachable;
}
