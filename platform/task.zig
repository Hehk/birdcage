const std = @import("std");
const h = @import("common.zig");
pub const c = @cImport({
    @cInclude("ucontext.h");
    @cInclude("event2/event.h");
    @cInclude("event2/http.h");
    @cInclude("event2/buffer.h");
    @cInclude("curl/curl.h");
});
pub var base: *c.event_base = undefined;
var scheduler: c.ucontext_t = undefined;
var current: ?*Fiber = null;
const Fiber = struct {
    context: c.ucontext_t,
    stack: []align(std.heap.page_size_min) u8,
    callback: h.abi.RocErasedCallable,
    done: bool = false,
};
fn entry() callconv(.c) void {
    const f = current.?;
    h.abi.roc_deferred(f.callback);
    f.done = true;
}
fn resumeTask(_: c_int, _: c_short, opaque_f: ?*anyopaque) callconv(.c) void {
    const f: *Fiber = @ptrCast(@alignCast(opaque_f.?));
    current = f;
    if (c.swapcontext(&scheduler, &f.context) != 0) @panic("swapcontext");
    current = null;
    if (f.done) {
        std.posix.munmap(f.stack);
        h.A.destroy(f);
    }
}
fn after(ms: u64, f: *Fiber) void {
    const tv: c.timeval = .{ .tv_sec = @intCast(ms / 1000), .tv_usec = @intCast(ms % 1000 * 1000) };
    if (c.event_base_once(base, -1, c.EV_TIMEOUT, resumeTask, f, &tv) != 0) @panic("event_base_once");
}
export fn roc_task_run(callback: h.abi.RocErasedCallable) void {
    const f = h.A.create(Fiber) catch @panic("out of memory");
    const guard = std.heap.pageSize();
    const stack = std.posix.mmap(null, guard + 2 * 1024 * 1024, std.posix.PROT.READ | std.posix.PROT.WRITE, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .STACK = true }, -1, 0) catch @panic("mmap");
    std.posix.mprotect(stack[0..guard], std.posix.PROT.NONE) catch @panic("mprotect");
    f.* = .{ .callback = callback, .context = undefined, .stack = stack };
    if (c.getcontext(&f.context) != 0) @panic("getcontext");
    f.context.uc_stack = .{ .ss_sp = stack[guard..].ptr, .ss_size = stack.len - guard, .ss_flags = 0 };
    // Returning from entry switches back before resumeTask releases the stack.
    f.context.uc_link = &scheduler;
    c.makecontext(&f.context, entry, 0);
    after(0, f);
}
export fn roc_defer(callback: h.abi.RocErasedCallable) void {
    roc_task_run(callback);
}
pub fn running() bool {
    return current != null;
}
fn park() void {
    if (c.swapcontext(&current.?.context, &scheduler) != 0) @panic("swapcontext");
}
export fn roc_task_sleep(ms: u64) void {
    if (current) |f| {
        after(ms, f);
        park();
    } else std.posix.nanosleep(ms / 1000, ms % 1000 * std.time.ns_per_ms);
}
// One-shot readiness: remove all the other watches before resuming this stack.
const Wait = struct {
    events: std.ArrayList(*c.event) = .empty,
    fiber: *Fiber,
    fn wake(_: c_int, _: c_short, ptr: ?*anyopaque) callconv(.c) void {
        const self: *Wait = @ptrCast(@alignCast(ptr.?));
        for (self.events.items) |ev| _ = c.event_del(ev);
        after(0, self.fiber);
    }
    fn watch(self: *Wait, fd: c_int, flags: c_short, tv: ?*const c.timeval) !void {
        const ev = c.event_new(base, fd, flags, wake, self) orelse return error.OutOfMemory;
        errdefer c.event_free(ev);
        try self.events.append(h.A, ev);
        if (c.event_add(ev, tv) != 0) {
            _ = self.events.pop();
            return error.EventAdd;
        }
    }
};
pub fn wait(fds: []const c.curl_waitfd, ms: u64) !void {
    var w = Wait{ .fiber = current.? };
    defer {
        for (w.events.items) |ev| c.event_free(ev);
        w.events.deinit(h.A);
    }
    for (fds) |fd| {
        var flags: c_short = 0;
        if (fd.events & c.CURL_WAIT_POLLIN != 0) flags |= c.EV_READ;
        if (fd.events & c.CURL_WAIT_POLLOUT != 0) flags |= c.EV_WRITE;
        if (flags != 0) try w.watch(fd.fd, flags, null);
    }
    try w.watch(-1, c.EV_TIMEOUT, &.{ .tv_sec = @intCast(ms / 1000), .tv_usec = @intCast(ms % 1000 * 1000) });
    park();
}
