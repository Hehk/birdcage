const std = @import("std");
const h = @import("common.zig");
const T = h.abi.RunnerRunResult;

export fn roc_runner_run(workspace: h.Str, identity: h.Str, source: h.Str) T {
    return submit(workspace, identity, source, false);
}

export fn roc_runner_cleanup(workspace: h.Str, identity: h.Str, source: h.Str) T {
    return submit(workspace, identity, source, true);
}

fn submit(workspace: h.Str, identity: h.Str, source: h.Str, cleaning: bool) T {
    defer workspace.decref(&h.host);
    defer identity.decref(&h.host);
    defer source.decref(&h.host);
    return invoke(workspace.asSlice(), identity.asSlice(), source.asSlice(), cleaning) catch |e| h.fail(T, h.str(@errorName(e)));
}

fn invoke(workspace: []const u8, identity: []const u8, source: []const u8, cleaning: bool) !T {
    for ([_][]const u8{ workspace, identity }) |arg| if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.EmbeddedNul;
    var buf: [32]u8 = undefined;
    const parent = try std.fmt.bufPrint(&buf, "{d}", .{std.os.linux.getpid()});
    const args = [_][]const u8{ "build/codemode/runner", parent, workspace, identity, "cleanup" };
    var child = try std.process.spawn(h.io, .{
        .argv = if (cleaning) &args else args[0..4],
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
    });
    defer child.kill(h.io);
    try child.stdin.?.writeStreamingAll(h.io, source);
    child.stdin.?.close(h.io);
    child.stdin = null;
    var buffer: [4096]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(h.io, &buffer);
    const result = try reader.interface.allocRemaining(h.A, .limited(48007));
    defer h.A.free(result);
    if (!std.unicode.utf8ValidateSlice(result)) return error.InvalidRunnerOutput;
    switch (try child.wait(h.io)) {
        .exited => |code| return switch (code) {
            0 => h.ok(T, h.str(result)),
            1 => h.fail(T, h.str(result)),
            else => error.RunnerFailed,
        },
        else => return error.RunnerInterrupted,
    }
}
