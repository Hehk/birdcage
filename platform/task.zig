const std = @import("std");
const h = @import("common.zig");

pub var group: std.Io.Group = .init;

export fn roc_task_run(callback: h.abi.RocErasedCallable) void {
    group.concurrent(h.io, h.abi.roc_deferred, .{callback}) catch @panic("cannot schedule Roc callback");
}

export fn roc_defer(callback: h.abi.RocErasedCallable) void {
    roc_task_run(callback);
}

export fn roc_task_sleep(ms: u64) void {
    h.io.sleep(.fromNanoseconds(@as(i96, ms) * std.time.ns_per_ms), .awake) catch unreachable;
}
