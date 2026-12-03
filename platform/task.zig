const std = @import("std");
const h = @import("common.zig");
pub var pool: @import("scheduler.zig").Scheduler = undefined;
const Callback = h.abi.RocErasedCallable;
const Result = h.abi.TaskTry_runResult;
fn invoke(cb: Callback) void {
    h.enter();
    defer h.leave();
    h.abi.roc_deferred(cb);
}
export fn roc_task_run(cb: Callback) Result {
    pool.submit(.background, invoke, .{cb}) catch |e| {
        h.abi.decrefErasedCallable(cb, &h.host);
        return h.fail(Result, h.str(@errorName(e)));
    };
    return h.ok(Result, .{});
}
export fn roc_defer(cb: Callback) void {
    const result = roc_task_run(cb);
    defer result.decref(&h.host);
    if (result.tag == .Err) std.debug.print("Deferred task rejected: {s}\n", .{result.payload.err.asSlice()});
}
export fn roc_task_sleep(ms: u64) void {
    h.leave();
    defer h.enter();
    h.io.sleep(.fromNanoseconds(@as(i96, ms) * std.time.ns_per_ms), .awake) catch unreachable;
}
