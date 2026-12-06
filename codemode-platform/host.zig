const std = @import("std");
const abi = @import("abi");
const guest_pipe = @import("guest_pipe.zig");
const linux = std.os.linux;

// Guest faults terminate the process; startup needn't install an alternate signal stack.
pub const std_options: std.Options = .{ .signal_stack_size = null, .enable_segfault_handler = false };

var memory: [16 * 1024 * 1024]u8 = undefined;
var arena = std.heap.FixedBufferAllocator.init(&memory);
var env: abi.RocEnv = .{ .allocator = undefined, .roc_io = abi.RocIo.freestanding() };
var host = abi.makeRocHost(&env);

pub fn main() void {
    env.allocator = arena.allocator();
    const result = abi.roc_script();
    defer result.decref(&host);
    const value = if (result.tag == .Ok) result.payload_ok() else result.payload_err();
    send(if (result.tag == .Ok) .ok else .err, value.asSlice());
}
fn send(kind: guest_pipe.Kind, data: []const u8) void {
    const header = guest_pipe.encode(kind, data.len) catch linux.exit_group(2);
    writeAll(&header);
    writeAll(data);
}
fn writeAll(bytes: []const u8) void {
    var left = bytes;
    while (left.len != 0) {
        const n = linux.write(1, left.ptr, left.len);
        if (n == 0 or n > left.len) linux.exit_group(2);
        left = left[n..];
    }
}
fn readAll(bytes: []u8) void {
    var left = bytes;
    while (left.len != 0) {
        const n = linux.read(0, left.ptr, left.len);
        if (n == 0 or n > left.len) linux.exit_group(2);
        left = left[n..];
    }
}
const Result = abi.ToolsBashResult;

export fn bc_read(path: abi.RocStr) Result {
    defer path.decref(&host);
    if (path.asSlice().len > guest_pipe.Kind.read.limit()) return tooLarge();
    return request(.read, path.asSlice());
}
export fn bc_write(path: abi.RocStr, content: abi.RocStr) Result {
    defer path.decref(&host);
    defer content.decref(&host);
    return call(.{ .write = .{ .path = path.asSlice(), .content = content.asSlice() } });
}
export fn bc_edit(path: abi.RocStr, old: abi.RocStr, new: abi.RocStr) Result {
    defer path.decref(&host);
    defer old.decref(&host);
    defer new.decref(&host);
    return call(.{ .edit = .{ .path = path.asSlice(), .oldText = old.asSlice(), .newText = new.asSlice() } });
}
export fn bc_bash(command: abi.RocStr) Result {
    defer command.decref(&host);
    return call(.{ .bash = command.asSlice() });
}

var call_buffer: [guest_pipe.Kind.call.limit()]u8 = undefined;
fn call(args: guest_pipe.Call) Result {
    var writer = std.Io.Writer.fixed(&call_buffer);
    std.json.Stringify.value(args, .{}, &writer) catch return tooLarge();
    return request(.call, writer.buffered());
}
fn tooLarge() Result {
    return .{ .tag = .Err, .payload = .{ .err = abi.RocStr.fromSlice("Workspace request too large", &host) } };
}
fn request(kind: guest_pipe.Kind, bytes: []const u8) Result {
    send(kind, bytes);
    var header: guest_pipe.Header = undefined;
    readAll(&header);
    const frame = guest_pipe.decode(&header) catch linux.exit_group(2);
    if (frame.kind != .ok and frame.kind != .err) linux.exit_group(2);
    var buf: [guest_pipe.value_limit]u8 = undefined;
    const payload = buf[0..frame.size];
    readAll(payload);
    const value = abi.RocStr.fromSlice(payload, &host);
    return switch (frame.kind) {
        .ok => .{ .tag = .Ok, .payload = .{ .ok = value } },
        .err => .{ .tag = .Err, .payload = .{ .err = value } },
        else => unreachable,
    };
}
export fn roc_alloc(n: usize, alignment: usize) *anyopaque {
    return host.roc_alloc(&host, n, alignment);
}
export fn roc_dealloc(p: *anyopaque, alignment: usize) void {
    host.roc_dealloc(&host, p, alignment);
}
export fn roc_realloc(p: *anyopaque, n: usize, alignment: usize) *anyopaque {
    return host.roc_realloc(&host, p, n, alignment);
}
export fn roc_crashed(_: [*]const u8, _: usize) noreturn {
    linux.exit_group(3);
}
export fn roc_expect_failed(_: [*]const u8, _: usize) void {
    linux.exit_group(3);
}
export fn roc_dbg(_: [*]const u8, _: usize) void {}
