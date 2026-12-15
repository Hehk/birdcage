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

// The caller owns the request until the receiver transfers the reply back.
const Request = struct {
    message: h.Str,
    ready: std.Io.Event = .unset,
};
var mailbox = std.Io.Queue(*Request).init(&.{});
var current: ?*Request = null;

pub fn closeMailbox() void {
    mailbox.close(h.io);
}

const Response = h.abi.TaskCallResult;
export fn roc_task_call(message: h.Str) Response {
    var request: Request = .{ .message = message };
    mailbox.putOneUncancelable(h.io, &request) catch {
        message.decref(&h.host);
        return h.fail(Response, .{});
    };
    request.ready.waitUncancelable(h.io);
    return h.ok(Response, request.message);
}

export fn roc_task_receive() Response {
    std.debug.assert(current == null);
    current = mailbox.getOneUncancelable(h.io) catch return h.fail(Response, .{});
    return h.ok(Response, current.?.message);
}

export fn roc_task_reply(message: h.Str) void {
    const request = current.?;
    current = null;
    request.message = message;
    request.ready.set(h.io);
}

export fn roc_task_sleep(ms: u64) void {
    const duration = std.Io.Duration.fromNanoseconds(
        @as(i96, ms) * std.time.ns_per_ms,
    );
    h.io.sleep(duration, .awake) catch unreachable;
}
