const std = @import("std");
const h = @import("common.zig");
pub var jobs: @import("scheduler.zig").Scheduler = undefined;
const Callback = h.abi.RocErasedCallable;
const Result = h.abi.TaskRun_boxedResult;

fn invoke(cb: Callback) void {
    h.abi.roc_deferred(cb);
}

export fn roc_task_run(cb: Callback) Result {
    jobs.submit(.background, invoke, .{cb}) catch |e| {
        h.abi.decrefErasedCallable(cb, &h.host);
        return h.fail(Result, switch (e) {
            error.QueueFull => .queue_full,
            error.OutOfMemory => .out_of_memory,
            error.ConcurrencyUnavailable => .concurrency_unavailable,
        });
    };
    return h.ok(Result, .{});
}

export fn roc_defer(cb: Callback) void {
    const result = roc_task_run(cb);
    if (result.tag == .Err) {
        std.debug.print("Deferred task rejected: {t}\n", .{result.payload.err});
    }
}

export fn roc_task_sleep(ms: u64) void {
    const duration = std.Io.Duration.fromNanoseconds(
        @as(i96, ms) * std.time.ns_per_ms,
    );
    h.io.sleep(duration, .awake) catch unreachable;
}
