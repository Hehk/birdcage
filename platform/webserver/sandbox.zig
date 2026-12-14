const std = @import("std");
const h = @import("common.zig");
const Result = h.abi.SandboxBashResult;

export fn roc_sandbox_bash(directory: h.Str, command: h.Str, limit: u64) Result {
    defer directory.decref(&h.host);
    defer command.decref(&h.host);
    return run(directory.asSlice(), command.asSlice(), @intCast(@min(limit, 65536))) catch |err|
        h.fail(Result, switch (err) {
            error.EmbeddedNul => .{ .tag = .InvalidCommand, .payload = undefined },
            else => .{ .tag = .SandboxUnavailable, .payload = .{ .sandbox_unavailable = h.str(@errorName(err)) } },
        });
}

fn run(directory: []const u8, command: []const u8, limit: usize) !Result {
    const io = h.io;
    var arena = std.heap.ArenaAllocator.init(h.A);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.Io.Dir.cwd().openDir(io, directory, .{ .follow_symlinks = false });
    defer root.close(io);
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const absolute = path[0..try root.realPath(io, &path)];
    if (std.mem.indexOfScalar(u8, command, 0) != null) return error.EmbeddedNul;
    if (std.mem.indexOfScalar(u8, absolute, ':') != null) return error.InvalidVolumePath;
    const volume = try std.fmt.allocPrint(a, "{s}:/workspace:rw", .{absolute});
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
    return collect(a, &child, reader, limit) catch |err| {
        child.kill(io);
        return h.fail(Result, .{ .tag = .ExecutionFailed, .payload = .{ .execution_failed = h.str(@errorName(err)) } });
    };
}

fn collect(a: std.mem.Allocator, child: *std.process.Child, reader: std.Io.File, limit: usize) !Result {
    const io = h.io;
    var out: std.ArrayList(u8) = .empty;
    var truncated = false;
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = reader.readStreaming(io, &.{&buf}) catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        if (n == 0) break;
        const keep = @min(n, limit - out.items.len);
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
        const valid = len > 0 and len <= tail.len and std.unicode.utf8ValidateSlice(tail[0..len]);
        const chunk = if (valid) tail[0..len] else "�";
        if (chunk.len > limit - utf8.items.len) {
            truncated = true;
            break;
        }
        try utf8.appendSlice(a, chunk);
        tail = tail[if (valid) len else 1..];
    }
    return h.ok(Result, @as(@FieldType(@FieldType(Result, "payload"), "ok"), .{
        .status = status,
        .output = h.str(utf8.items),
        .truncated = truncated,
    }));
}
