const std = @import("std");
pub const abi = @import("abi");
pub var io: std.Io = undefined;
pub var environ: std.process.Environ = undefined;
pub const A = std.heap.c_allocator;
pub const Str = abi.RocStr;
pub const Strings = abi.RocList(Str);
pub const Bytes = abi.RocListWith(u8, false);
fn stderr(_: ?*anyopaque, bytes: []const u8) void {
    std.Io.File.stderr().writeStreamingAll(io, bytes) catch {};
}
fn fatal(_: ?*anyopaque) noreturn {
    std.process.exit(1);
}
var env: abi.RocEnv = .{
    .allocator = A,
    .roc_io = .{
        .ctx = null,
        .vtable = &.{
            .writeStderr = stderr,
            .onFatal = fatal,
        },
    },
};
pub var host = abi.makeRocHost(&env);
pub fn str(s: []const u8) Str {
    return Str.fromSlice(s, &host);
}
pub fn ok(comptime T: type, value: anytype) T {
    return .{ .tag = .Ok, .payload = .{ .ok = value } };
}
pub fn Error(comptime T: type) type {
    return @FieldType(@FieldType(T, "payload"), "err");
}
pub fn fail(comptime T: type, value: Error(T)) T {
    return .{ .tag = .Err, .payload = .{ .err = value } };
}
pub fn cstr(s: []const u8) ![:0]u8 {
    if (std.mem.indexOfScalar(u8, s, 0) != null) return error.EmbeddedNul;
    return A.dupeSentinel(u8, s, 0);
}
