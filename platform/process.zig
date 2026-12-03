const std = @import("std");
const h = @import("common.zig");
const c = @cImport({
    @cInclude("spawn.h");
    @cInclude("sys/wait.h");
    @cInclude("fcntl.h");
    @cInclude("errno.h");
});
const T = h.abi.ProcessRunResult;
fn run(program: []const u8, args: []const h.Str) !h.abi.ProcessRunOk {
    var arena = std.heap.ArenaAllocator.init(h.A);
    defer arena.deinit();
    const a = arena.allocator();
    const argv = try a.allocSentinel(?[*:0]u8, args.len + 1, null);
    for (argv, 0..) |*slot, i| {
        const s = if (i == 0) program else args[i - 1].asSlice();
        if (std.mem.indexOfScalar(u8, s, 0) != null) return error.EmbeddedNul;
        slot.* = try a.dupeZ(u8, s);
    }
    const pipe = try std.posix.pipe2(.{ .CLOEXEC = true });
    const reader = std.fs.File{ .handle = pipe[0] };
    var reader_open = true;
    defer if (reader_open) reader.close();
    var pid: c.pid_t = undefined;
    {
        defer std.posix.close(pipe[1]);
        var actions: c.posix_spawn_file_actions_t = undefined;
        if (c.posix_spawn_file_actions_init(&actions) != 0) return error.SpawnActions;
        defer _ = c.posix_spawn_file_actions_destroy(&actions);
        if (c.posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", c.O_RDONLY, 0) != 0 or c.posix_spawn_file_actions_adddup2(&actions, pipe[1], 1) != 0 or c.posix_spawn_file_actions_adddup2(&actions, pipe[1], 2) != 0) return error.SpawnActions;
        const rc = c.posix_spawnp(&pid, argv[0].?, &actions, null, @ptrCast(argv.ptr), @ptrCast(std.c.environ));
        switch (rc) {
            0 => {},
            c.ENOENT => return error.FileNotFound,
            c.EACCES => return error.AccessDenied,
            else => return error.SpawnFailed,
        }
    }
    var reaped = false;
    errdefer if (!reaped) {
        reader.close();
        reader_open = false;
        _ = std.posix.waitpid(pid, 0);
    };
    var out: std.ArrayList(u8) = .empty;
    var truncated = false;
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = try reader.read(&buf);
        if (n == 0) break;
        const keep = @min(n, 65536 - out.items.len);
        truncated = truncated or keep < n;
        try out.appendSlice(a, buf[0..keep]);
    }
    const status = std.posix.waitpid(pid, 0).status;
    reaped = true;
    if (!std.posix.W.IFEXITED(status)) return error.ChildSignaled;
    var utf8: std.ArrayList(u8) = .empty;
    var tail = out.items;
    while (tail.len != 0) {
        const len = std.unicode.utf8ByteSequenceLength(tail[0]) catch 0;
        if (len > 0 and len <= tail.len and std.unicode.utf8ValidateSlice(tail[0..len])) {
            try utf8.appendSlice(a, tail[0..len]);
            tail = tail[len..];
        } else {
            try utf8.appendSlice(a, "�");
            tail = tail[1..];
        }
    }
    return .{ .status = std.posix.W.EXITSTATUS(status), .output = h.str(utf8.items), .truncated = truncated };
}
export fn roc_process_run(p: h.Str, args: h.Strings) T {
    defer p.decref(&h.host);
    defer h.abi.decrefListOfStr(args, &h.host);
    return h.ok(T, run(p.asSlice(), args.items()) catch |e| return h.fail(T, h.str(@errorName(e))));
}
