const std = @import("std");
const h = @import("common.zig");

// Zig 0.17.1's Uring backend has no TCP connect/accept. Only the network
// operation runs on Threaded; a pipe wakes its caller on the Roc thread.
pub var pool: std.Io.Threaded = undefined;

pub fn run(comptime work: anytype, args: std.meta.ArgsTuple(@TypeOf(work))) @typeInfo(@TypeOf(work)).@"fn".return_type.? {
    const Result = @typeInfo(@TypeOf(work)).@"fn".return_type.?;
    const Worker = struct {
        fn call(write_end: std.Io.File, params: @TypeOf(args)) Result {
            defer write_end.close(pool.io()); // EOF signals completion, including errors.
            return @call(.auto, work, params);
        }
    };
    const fds = try std.Io.Uring.pipe2(.{ .CLOEXEC = true });
    const read_end: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    defer read_end.close(h.io);
    const write_end: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    var worker = pool.io().concurrent(Worker.call, .{ write_end, args }) catch |e| {
        write_end.close(h.io);
        return e;
    };
    var byte: [1]u8 = undefined;
    _ = read_end.readStreaming(h.io, &.{&byte}) catch |e| switch (e) {
        error.EndOfStream => return worker.await(pool.io()),
        else => return worker.cancel(pool.io()),
    };
    unreachable;
}
