const std = @import("std");
const abi = @import("abi");
const print = std.debug.print;
const eql = std.mem.eql;
const allocator = std.heap.page_allocator;

pub fn main(init: std.process.Init.Minimal) u8 {
    const argv = init.args.vector;
    var check = false;
    var deny_warnings = false;
    for (argv[1..]) |arg| {
        if (eql(u8, std.mem.span(arg), "--check")) {
            check = true;
        } else if (eql(u8, std.mem.span(arg), "--deny-warnings")) {
            deny_warnings = true;
        } else {
            print("usage: {s} [--check] [--deny-warnings]\n", .{argv[0]});
            return 2;
        }
    }

    const result = abi.roc_main();
    defer result.decref(&host);
    var failed = false;
    for (result.issues.items()) |*issue| switch (issue.tag) {
        .Error => {
            print("error: {s}\n", .{issue.payload_error().asSlice()});
            failed = true;
        },
        .Warning => {
            print("warning: {s}\n", .{issue.payload_warning().asSlice()});
            if (deny_warnings) failed = true;
        },
    };
    if (failed) return 1;

    for (result.files.items()) |*file| {
        const path = file.path.asSlice();
        output(path, file.content.asSlice(), check) catch |err| {
            print("error: {s}: {t}\n", .{ path, err });
            failed = true;
        };
    }
    return @intFromBool(failed);
}

fn outputDir(io: std.Io, path: []const u8, check: bool) !std.Io.Dir {
    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    errdefer dir.close(io);
    // Open one component at a time so a symlink anywhere in the path can't redirect output.
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or eql(u8, part, ".") or eql(u8, part, "..") or std.mem.indexOfScalar(u8, part, 0) != null) return error.InvalidPath;
        if (parts.peek() == null) break;
        if (!check) dir.createDir(io, part, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const child = try dir.openDir(io, part, .{ .follow_symlinks = false });
        dir.close(io);
        dir = child;
    }
    return dir;
}

fn output(path: []const u8, content: []const u8, check: bool) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    const dir = try outputDir(io, path, check);
    defer dir.close(io);
    const name = std.fs.path.basename(path);
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (stat) |existing| {
        if (existing.kind != .file) return error.NotRegularFile;
        const file = try dir.openFile(io, name, .{ .follow_symlinks = false });
        defer file.close(io);
        const buffer = try allocator.alloc(u8, content.len + 1);
        defer allocator.free(buffer);
        const len = try file.readPositionalAll(io, buffer, 0);
        if (eql(u8, buffer[0..len], content)) return;
    } else if (check) return error.FileNotFound;
    if (check) return error.OutOfDate;

    var pending = try dir.createFileAtomic(io, name, .{ .replace = true });
    defer pending.deinit(io);
    try pending.file.writeStreamingAll(io, content);
    try pending.replace(io);
    print("Generated {s}\n", .{path});
}

var env: abi.RocEnv = .{ .allocator = allocator, .roc_io = .default() };
var host = abi.makeRocHost(&env);

export fn roc_alloc(len: usize, alignment: usize) *anyopaque {
    return host.roc_alloc(&host, len, alignment);
}
export fn roc_dealloc(ptr: *anyopaque, alignment: usize) void {
    host.roc_dealloc(&host, ptr, alignment);
}
export fn roc_realloc(ptr: *anyopaque, len: usize, alignment: usize) *anyopaque {
    return host.roc_realloc(&host, ptr, len, alignment);
}
export fn roc_dbg(p: [*]const u8, len: usize) void {
    host.roc_dbg(&host, p, len);
}
export fn roc_expect_failed(p: [*]const u8, len: usize) void {
    host.roc_expect_failed(&host, p, len);
}
export fn roc_crashed(p: [*]const u8, len: usize) noreturn {
    abi.DefaultHandlers.rocCrashed(&host, p, len);
    unreachable;
}
