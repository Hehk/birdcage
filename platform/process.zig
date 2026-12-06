const std = @import("std");
const h = @import("common.zig");
const T = h.abi.ProcessRunResult;
fn run(argv: []const []const u8) !h.abi.ProcessRunOk {
    var arena = std.heap.ArenaAllocator.init(h.A);
    defer arena.deinit();
    const a = arena.allocator();
    for (argv) |arg| {
        if (std.mem.findScalar(u8, arg, 0) != null) return error.EmbeddedNul;
    }
    const fds = try std.Io.Uring.pipe2(.{ .CLOEXEC = true });
    const reader: std.Io.File = .{
        .handle = fds[0],
        .flags = .{ .nonblocking = false },
    };
    defer reader.close(h.io);
    var child = blk: {
        const writer: std.Io.File = .{
            .handle = fds[1],
            .flags = .{ .nonblocking = false },
        };
        defer writer.close(h.io);
        break :blk try std.process.spawn(h.io, .{
            .argv = argv,
            .stdin = .ignore,
            .stdout = .{ .file = writer },
            .stderr = .{ .file = writer },
        });
    };
    errdefer child.kill(h.io);
    var out: std.ArrayList(u8) = .empty;
    var truncated = false;
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = reader.readStreaming(h.io, &.{&buf}) catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        if (n == 0) break;
        const keep = @min(n, 65536 - out.items.len);
        truncated = truncated or keep < n;
        try out.appendSlice(a, buf[0..keep]);
    }
    const status = switch (try child.wait(h.io)) {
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
    return .{
        .status = status,
        .output = h.str(utf8.items),
        .truncated = truncated,
    };
}
export fn roc_process_run(p: h.Str, args: h.Strings) T {
    defer p.decref(&h.host);
    defer h.abi.decrefListOfStr(args, &h.host);
    const argv = h.A.alloc([]const u8, args.items().len + 1) catch return h.fail(T, h.str("OutOfMemory"));
    defer h.A.free(argv);
    argv[0] = p.asSlice();
    for (args.items(), argv[1..]) |arg, *slot| slot.* = arg.asSlice();
    const result = run(argv) catch |e|
        return h.fail(T, h.str(@errorName(e)));
    return h.ok(T, result);
}

export fn roc_workspace_bash(directory: h.Str, command: h.Str) T {
    defer directory.decref(&h.host);
    defer command.decref(&h.host);
    var buf: [32]u8 = undefined;
    const parent = std.fmt.bufPrint(&buf, "{d}", .{std.os.linux.getpid()}) catch unreachable;
    const result = run(&.{ "build/codemode/launch", "bash", parent, directory.asSlice(), command.asSlice() }) catch |e|
        return h.fail(T, h.str(@errorName(e)));
    return h.ok(T, result);
}
