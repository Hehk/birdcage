const std = @import("std");

pub fn run(a: std.mem.Allocator, io: std.Io, directory: []const u8, command: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, command, 0) != null) return error.EmbeddedNul;
    var parent_buf: [32]u8 = undefined;
    const parent = try std.fmt.bufPrint(&parent_buf, "{d}", .{std.os.linux.getpid()});
    const fds = try std.Io.Uring.pipe2(.{ .CLOEXEC = true });
    const reader: std.Io.File = .{
        .handle = fds[0],
        .flags = .{ .nonblocking = false },
    };
    defer reader.close(io);
    var child = blk: {
        const writer: std.Io.File = .{
            .handle = fds[1],
            .flags = .{ .nonblocking = false },
        };
        defer writer.close(io);
        break :blk try std.process.spawn(io, .{
            .argv = &.{ "build/codemode/launch", "bash", parent, directory, command },
            .stdin = .ignore,
            .stdout = .{ .file = writer },
            .stderr = .{ .file = writer },
        });
    };
    errdefer child.kill(io);
    var out: std.ArrayList(u8) = .empty;
    var truncated = false;
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = reader.readStreaming(io, &.{&buf}) catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        if (n == 0) break;
        const keep = @min(n, 65536 - out.items.len);
        truncated = truncated or keep < n;
        try out.appendSlice(a, buf[0..keep]);
    }
    const status = switch (try child.wait(io)) {
        .exited => |code| code,
        else => return error.ChildSignaled,
    };
    var utf8: std.ArrayList(u8) = .empty;
    var tail = out.items;
    while (tail.len != 0) {
        const len = std.unicode.utf8ByteSequenceLength(tail[0]) catch 0;
        if (len > 0 and len <= tail.len and
            std.unicode.utf8ValidateSlice(tail[0..len]))
        {
            try utf8.appendSlice(a, tail[0..len]);
            tail = tail[len..];
        } else {
            try utf8.appendSlice(a, "�");
            tail = tail[1..];
        }
    }
    return std.fmt.allocPrint(a, "exit status: {d}\n{s}{s}", .{ status, utf8.items, if (truncated) "\n[output truncated]" else "" });
}
