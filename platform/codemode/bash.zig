const std = @import("std");

pub fn run(a: std.mem.Allocator, io: std.Io, directory: []const u8, command: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, command, 0) != null) return error.EmbeddedNul;
    if (std.mem.indexOfScalar(u8, directory, ':') != null) return error.InvalidVolumePath;
    const volume = try std.fmt.allocPrint(a, "{s}:/workspace:rw", .{directory});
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
            .argv = &.{
                "smolvm",         "machine",    "run",                                              "--image",   "debian:bookworm-slim",
                "--unprivileged", "--timeout",  "30s",                                              "--volume",  volume,
                "--workdir",      "/workspace", "--",                                               "/bin/bash", "--noprofile",
                "--norc",         "-c",
                // Merge guest stderr without mixing VM startup messages into the tool reply.
                        "exec /bin/bash --noprofile --norc -c \"$1\" 2>&1", "birdcage",  command,
            },
            .stdin = .ignore,
            .stdout = .{ .file = writer },
            .stderr = .inherit,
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
