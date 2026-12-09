const std = @import("std");

fn command(io: std.Io, argv: []const []const u8) !bool {
    // stdout is reserved for the artifact, never compiler diagnostics.
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdout = .{ .file = .stderr() },
    });
    return (try child.wait(io)).success();
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    try std.posix.setrlimit(.NPROC, .{ .cur = 64, .max = 64 });
    return compileWasm(io);
}

fn compileWasm(io: std.Io) !u8 {
    var body: [16 * 1024 + 1]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(io, &.{});
    const size = try stdin.interface.readSliceShort(&body);
    const source = body[0..size];
    if (size == body.len or std.mem.trim(u8, source, " \t\r\n").len == 0 or !std.unicode.utf8ValidateSlice(source)) {
        try std.Io.File.stderr().writeStreamingAll(io, "Expected a nonempty UTF-8 main! body of at most 16 KiB\n");
        return 2;
    }
    {
        const app = try std.Io.Dir.cwd().createFile(io, "/tmp/codemode.roc", .{ .exclusive = true });
        defer app.close(io);
        try app.writeStreamingAll(io, "app [main!] { pf: platform \"../platform/main.roc\" }\nimport pf.Tools\nmain! = |_input| {\n");
        var lines = std.mem.splitScalar(u8, source, '\n');
        var buffer: [4096]u8 = undefined;
        var writer = app.writerStreaming(io, &buffer);
        while (lines.next()) |line| try writer.interface.print("    {s}\n", .{line});
        try writer.interface.writeAll("}\n");
        try writer.interface.flush();
    }
    if (!try command(io, &.{
        "/roc", "build", "--jobs=1", "--no-cache", "--opt=dev", "--target=wasm32", "--output=/tmp/script.a", "/tmp/codemode.roc",
    })) return 2;
    if (!try command(io, &.{
        "/zig",    "wasm-ld",       "--threads=1", "--no-entry",      "--export=run", "--export-memory", "--max-memory=4194304",
        "/host.o", "/tmp/script.a", "-o",          "/tmp/guest.wasm",
    })) return 1;
    return emit(io, "/tmp/guest.wasm", 1 << 20);
}

fn emit(io: std.Io, path: []const u8, limit: u64) !u8 {
    const guest = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer guest.close(io);
    if ((try guest.stat(io)).size > limit) {
        try std.Io.File.stderr().writeStreamingAll(io, "Compiled bundle too large\n");
        return 2;
    }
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
