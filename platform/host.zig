const std = @import("std");
const h = @import("common.zig");
const task = @import("task.zig");

const abi = h.abi;
comptime {
    _ = @import("sqlite.zig");
    _ = @import("files.zig");
    _ = @import("process.zig");
    _ = @import("http.zig");
    _ = @import("listener.zig");
}
var exit_code: ?i32 = null;
export fn main(argc: c_int, argv: [*][*:0]u8) c_int {
    const args = argv[1..@intCast(argc)];
    for (args) |arg| if (!std.unicode.utf8ValidateSlice(std.mem.span(arg))) {
        std.debug.print("Arguments must be valid UTF-8\n", .{});
        return 2;
    };
    var evented: std.Io.Evented = undefined;
    h.environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
    evented.init(h.A, .{ .thread_limit = 0, .environ = h.environ }) catch |e| {
        std.debug.print("Cannot initialize io_uring: {t}\n", .{e});
        return 1;
    };
    defer evented.deinit();
    h.io = evented.io();
    const net = @import("network.zig");
    net.pool = .init(h.A, .{ .environ = h.environ, .concurrent_limit = .limited(64) });
    defer net.pool.deinit();
    const list = h.Strings.allocate(args.len, &h.host);
    for (args, 0..) |arg, i| list.elements_ptr.?[i] = h.str(std.mem.span(arg));
    const status = abi.roc_main(list);
    task.group.await(h.io) catch unreachable;
    return exit_code orelse status;
}
export fn roc_alloc(len: usize, alignment: usize) *anyopaque {
    return h.host.roc_alloc(&h.host, len, alignment);
}
export fn roc_dealloc(ptr: *anyopaque, alignment: usize) void {
    h.host.roc_dealloc(&h.host, ptr, alignment);
}
export fn roc_realloc(ptr: *anyopaque, len: usize, alignment: usize) *anyopaque {
    return h.host.roc_realloc(&h.host, ptr, len, alignment);
}
export fn roc_dbg(p: [*]const u8, len: usize) void {
    std.debug.print("[ROC DBG] {s}\n", .{p[0..len]});
}
export fn roc_expect_failed(p: [*]const u8, len: usize) void {
    std.debug.print("[ROC EXPECT] {s}\n", .{p[0..len]});
}
export fn roc_crashed(p: [*]const u8, len: usize) noreturn {
    std.debug.print("[ROC CRASHED] {s}\n", .{p[0..len]});
    std.process.exit(1);
}
export fn roc_exit_code(code: i32) void {
    exit_code = code;
}
var line_lock: std.Io.Mutex = .init;
fn line(file: std.Io.File, s: h.Str) void {
    defer s.decref(&h.host);
    line_lock.lockUncancelable(h.io);
    defer line_lock.unlock(h.io);
    file.writeStreamingAll(h.io, s.asSlice()) catch std.process.exit(1);
    file.writeStreamingAll(h.io, "\n") catch std.process.exit(1);
}
export fn roc_stdout_line(s: h.Str) void {
    line(.stdout(), s);
}
export fn roc_stderr_line(s: h.Str) void {
    line(.stderr(), s);
}
export fn roc_env_var(name: h.Str) abi.EnvVarResult {
    defer name.decref(&h.host);
    const s = h.environ.getPosix(name.asSlice()) orelse return h.fail(abi.EnvVarResult, .not_found);
    if (!std.unicode.utf8ValidateSlice(s)) return h.fail(abi.EnvVarResult, .invalid_unicode);
    return h.ok(abi.EnvVarResult, h.str(s));
}
export fn roc_random_bytes(len: u8) abi.RandomBytesResult {
    const bytes = h.Bytes.allocate(len, &h.host);
    if (bytes.elements_ptr) |ptr| h.io.randomSecure(ptr[0..len]) catch |e| {
        bytes.decref(&h.host);
        return h.fail(abi.RandomBytesResult, h.str(@errorName(e)));
    };
    return h.ok(abi.RandomBytesResult, bytes);
}
