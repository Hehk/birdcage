//! TODO: Embed the Roc compiler as a library instead of invoking the `roc` CLI.
//! Pass the generated app and pinned platform sources through the library API
//! and return Wasm bytes or structured diagnostics to Birdcage. Keep source and
//! module resolution explicit so compiling a model submission does not inherit
//! the server's filesystem or network access. Embedding is not itself a sandbox.
const std = @import("std");

fn command(io: std.Io, dir: std.Io.Dir, env: *const std.process.Environ.Map, argv: []const []const u8) !std.process.Child.Term {
    // stdout is reserved for the artifact, never compiler diagnostics.
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .dir = dir },
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .{ .file = .stderr() },
    });
    return child.wait(io);
}

pub fn main(init: std.process.Init) !u8 {
    try std.posix.setrlimit(.CPU, .{ .cur = 25, .max = 25 });
    try std.posix.setrlimit(.AS, .{ .cur = 1 << 30, .max = 1 << 30 });
    try std.posix.setrlimit(.FSIZE, .{ .cur = 32 << 20, .max = 32 << 20 });
    try std.posix.setrlimit(.CORE, .{ .cur = 0, .max = 0 });
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.InvalidArguments;
    const agent = std.meta.stringToEnum(Agent, args[1]) orelse return error.InvalidAgent;
    return compileWasm(init, agent);
}

const Agent = enum { router, worker };

fn compileWasm(init: std.process.Init, agent: Agent) !u8 {
    const io = init.io;
    const a = init.arena.allocator();
    const cwd = std.Io.Dir.cwd();
    var body: [16 * 1024 + 1]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(io, &.{});
    const size = try stdin.interface.readSliceShort(&body);
    const source = body[0..size];
    if (size == body.len or std.mem.trim(u8, source, " \t\r\n").len == 0 or !std.unicode.utf8ValidateSlice(source)) {
        try std.Io.File.stderr().writeStreamingAll(io, "Expected a nonempty UTF-8 main! body of at most 16 KiB\n");
        return 2;
    }
    const roc = try cwd.realPathFileAlloc(io, ".tools/roc/roc", a);
    const bridge = try cwd.realPathFileAlloc(io, "build/codemode/wasm-host.o", a);
    var nonce: [16]u8 = undefined;
    try io.randomSecure(&nonce);
    const scratch = try std.fmt.allocPrint(a, "/tmp/birdcage-compile-{x}", .{@as(u128, @bitCast(nonce))});
    try cwd.createDir(io, scratch, .fromMode(0o700));
    defer cwd.deleteTree(io, scratch) catch {};
    const dir = try cwd.openDir(io, scratch, .{});
    defer dir.close(io);
    try dir.createDir(io, "platform", .fromMode(0o700));
    for ([_][]const u8{ "main.roc", "Tools.roc" }) |name| {
        const input = try std.fs.path.join(a, &.{ "codemode-platform", @tagName(agent), name });
        const dest = try std.fs.path.join(a, &.{ "platform", name });
        try cwd.copyFile(input, dir, dest, io, .{});
    }
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", scratch);
    try env.put("TMPDIR", scratch);
    {
        const app = try dir.createFile(io, "codemode.roc", .{ .exclusive = true });
        defer app.close(io);
        var lines = std.mem.splitScalar(u8, source, '\n');
        var buffer: [4096]u8 = undefined;
        var writer = app.writerStreaming(io, &buffer);
        try writer.interface.writeAll("app [main!] { pf: platform \"platform/main.roc\" }\nimport pf.Tools\nmain! = |_input| {\n");
        while (lines.next()) |line| try writer.interface.print("    {s}\n", .{line});
        try writer.interface.writeAll("}\n");
        try writer.interface.flush();
    }
    const build = try command(io, dir, &env, &.{
        roc, "build", "--jobs=1", "--no-cache", "--opt=dev", "--target=wasm32", "--output=script.a", "codemode.roc",
    });
    switch (build) {
        .exited => |code| switch (code) {
            0 => {},
            1, 2 => return 2,
            else => return 1,
        },
        else => return 1,
    }
    const link = try command(io, dir, &env, &.{
        "zig",  "wasm-ld",  "--threads=1", "--no-entry", "--export=run", "--export-memory", "--max-memory=4194304",
        bridge, "script.a", "-o",          "guest.wasm",
    });
    if (!link.success()) return 1;
    return emit(io, dir, "guest.wasm", 1 << 20);
}

fn emit(io: std.Io, dir: std.Io.Dir, path: []const u8, limit: u64) !u8 {
    const guest = try dir.openFile(io, path, .{});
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
