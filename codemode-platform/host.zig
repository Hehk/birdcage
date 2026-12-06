const std = @import("std");
const abi = @import("abi");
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
    send(if (result.tag == .Ok) 'O' else 'E', value.asSlice());
}
fn send(tag: u8, data: []const u8) void {
    if (tag != 'C' and data.len > 65536) linux.exit_group(2);
    var header: [5]u8 = undefined;
    header[0] = tag;
    std.mem.writeInt(u32, header[1..5], @intCast(data.len), .big);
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
export fn bc_read(path: abi.RocStr) abi.WorkspaceReadResult {
    return request(abi.WorkspaceReadResult, 'R', path);
}
export fn bc_call(args: abi.RocStr) abi.RequestCallResult {
    return request(abi.RequestCallResult, 'C', args);
}
fn request(comptime T: type, tag: u8, args: abi.RocStr) T {
    defer args.decref(&host);
    const max: usize = if (tag == 'C') 1 << 20 else 65536;
    if (args.asSlice().len > max) return .{ .tag = .Err, .payload = .{ .err = abi.RocStr.fromSlice("Workspace request too large", &host) } };
    send(tag, args.asSlice());
    var header: [5]u8 = undefined;
    readAll(&header);
    const n = std.mem.readInt(u32, header[1..5], .big);
    var buf: [65536]u8 = undefined;
    if (n > buf.len) linux.exit_group(2);
    readAll(buf[0..n]);
    const value = abi.RocStr.fromSlice(buf[0..n], &host);
    return switch (header[0]) {
        'O' => .{ .tag = .Ok, .payload = .{ .ok = value } },
        'E' => .{ .tag = .Err, .payload = .{ .err = value } },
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
