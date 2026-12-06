const std = @import("std");

fn command(io: std.Io, argv: []const []const u8) !bool {
    // stdout is reserved for the linked executable, never compiler diagnostics.
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdout = .{ .file = .stderr() },
    });
    return (try child.wait(io)).success();
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    try std.posix.setrlimit(.NPROC, .{ .cur = 64, .max = 64 });
    if (!try command(io, &.{
        "/roc",              "build",                  "--jobs=1",      "--no-cache", "--opt=dev",
        "--target=x64glibc", "--output=/tmp/script.a", "/codemode.roc",
    })) return 2;
    if (!try command(io, &.{
        "/zig",    "ld.lld",        "--threads=1", "-static",    "-z", "noexecstack",
        "/host.o", "/tmp/script.a", "-o",          "/tmp/guest",
    })) return 1;

    const guest = try std.Io.Dir.openFileAbsolute(io, "/tmp/guest", .{});
    defer guest.close(io);
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = guest.readStreaming(io, &.{&buf}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        try std.Io.File.stdout().writeStreamingAll(io, buf[0..n]);
    }
    return 0;
}
