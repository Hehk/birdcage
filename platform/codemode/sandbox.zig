const std = @import("std");
const h = @import("../common.zig");
const cwd = std.Io.Dir.cwd();
const File = std.Io.File;
pub const limit = 65536;

fn launch(mode: []const u8, path: []const u8, in: std.process.SpawnOptions.StdIo, out: std.process.SpawnOptions.StdIo, err: std.process.SpawnOptions.StdIo) !std.process.Child {
    var buf: [32]u8 = undefined;
    const parent = try std.fmt.bufPrint(&buf, "{d}", .{std.os.linux.getpid()});
    return std.process.spawn(h.io, .{ .argv = &.{ "build/codemode/launch", mode, parent, path }, .stdin = in, .stdout = out, .stderr = err });
}

pub fn start(guest: []const u8) !std.process.Child {
    return launch("guest", guest, .pipe, .pipe, .ignore);
}

pub fn compile(a: std.mem.Allocator, dir: std.Io.Dir, root: []const u8, source: []const u8) !?[]const u8 {
    const app = try dir.createFile(h.io, "app.roc", .{});
    defer dir.deleteFile(h.io, "app.roc") catch {};
    {
        defer app.close(h.io);
        var writer = std.Io.Writer.Allocating.init(a);
        try writer.writer.writeAll("app [main!] { pf: platform \"platform/main.roc\" }\nimport pf.Workspace\nmain! = |_input| {\n");
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |line| try writer.writer.print("    {s}\n", .{line});
        try writer.writer.writeAll("}\n");
        try app.writeStreamingAll(h.io, writer.written());
    }
    // If a previous compiler outlived its parent, never reuse its output inode.
    dir.deleteFile(h.io, "guest.next") catch |e| if (e != error.FileNotFound) return e;
    const obj = try dir.createFile(h.io, "guest.next", .{ .exclusive = true });
    defer obj.close(h.io);
    defer dir.deleteFile(h.io, "guest.next") catch {};
    const diag = try dir.createFile(h.io, "diagnostic", .{ .read = true });
    defer diag.close(h.io);
    defer dir.deleteFile(h.io, "diagnostic") catch {};
    const path = try std.fs.path.join(a, &.{ root, "app.roc" });
    var child = try launch("compile", path, .ignore, .{ .file = obj }, .{ .file = diag });
    defer child.kill(h.io);
    switch (try child.wait(h.io)) {
        .exited => |status| switch (status) {
            0 => {},
            2 => {
                var msg: [4096]u8 = undefined;
                const n = try diag.readPositionalAll(h.io, &msg, 0);
                return try std.fmt.allocPrint(a, "Roc compilation failed:\n{s}", .{if (std.unicode.utf8ValidateSlice(msg[0..n])) msg[0..n] else "Invalid UTF-8 diagnostic"});
            },
            else => return error.IsolatedBuildFailed,
        },
        else => return error.IsolatedBuildInterrupted,
    }
    try obj.setPermissions(h.io, .fromMode(0o500));
    try obj.sync(h.io);
    try dir.rename("guest.next", dir, "guest", h.io);
    try syncDir(dir);
    return null;
}

pub fn syncDir(dir: std.Io.Dir) !void {
    const file: File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
    try file.sync(h.io);
}

fn exact(file: File, bytes: []u8) !void {
    var pos: usize = 0;
    while (pos < bytes.len) {
        const n = try file.readStreaming(h.io, &.{bytes[pos..]});
        if (n == 0) return error.IncompleteFrame;
        pos += n;
    }
}

pub fn next(child: *std.process.Child) !h.abi.RunnerNextOk {
    const pipe = child.stdout orelse return error.GuestFinished;
    var header: [5]u8 = undefined;
    try exact(pipe, &header);
    const kind = switch (header[0]) {
        'R' => "read",
        'C' => "call",
        'O' => "ok",
        'E' => "err",
        else => return error.InvalidFrame,
    };
    const size = std.mem.readInt(u32, header[1..5], .big);
    const max: usize = if (header[0] == 'C') 1 << 20 else limit;
    if (size > max) return error.FrameTooLarge;
    const data = try h.A.alloc(u8, size);
    defer h.A.free(data);
    try exact(pipe, data);
    if (!std.unicode.utf8ValidateSlice(data)) return error.InvalidUtf8;
    if (header[0] == 'O' or header[0] == 'E') {
        var byte: [1]u8 = undefined;
        const n = pipe.readStreaming(h.io, &.{&byte}) catch |e| switch (e) {
            error.EndOfStream => 0,
            else => return e,
        };
        if (n != 0 or !(try child.wait(h.io)).success()) return error.InvalidFinish;
    }
    return .{ .kind = h.str(kind), .value = h.str(data) };
}

pub fn reply(child: *std.process.Child, ok: bool, value: []const u8) !void {
    const pipe = child.stdin orelse return error.GuestFinished;
    if (value.len > limit) return error.FrameTooLarge;
    var header: [5]u8 = undefined;
    header[0] = if (ok) 'O' else 'E';
    std.mem.writeInt(u32, header[1..5], @intCast(value.len), .big);
    try pipe.writeStreamingAll(h.io, &header);
    try pipe.writeStreamingAll(h.io, value);
}
