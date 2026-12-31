const std = @import("std");
const Io = @import("compile").CoreCtx;
const WasmFilesystem = @import("WasmFilesystem");
const Files = @This();

pub const Role = enum(u32) { worker, router };
pub const app_path = "/app/repl.roc";

app: []const u8,
role: Role,
fallback: WasmFilesystem.WasmContext = .{ .filename = app_path },

pub fn io(self: *Files, gpa: std.mem.Allocator) Io {
    var fs = WasmFilesystem.wasm(&self.fallback, gpa, .failing);
    fs.ctx = self;
    fs.vtable.readFile = read;
    fs.vtable.readFileInto = readInto;
    fs.vtable.fileExists = exists;
    fs.vtable.stat = stat;
    fs.vtable.listDir = listDir;
    return fs;
}

fn content(ctx: ?*anyopaque, path: []const u8) ?[]const u8 {
    const self: *Files = @ptrCast(@alignCast(ctx.?));
    if (std.mem.eql(u8, path, app_path)) return self.app;
    if (std.mem.eql(u8, path, "/app/platform/main.roc")) return switch (self.role) {
        .worker => @embedFile("worker/main.roc"),
        .router => @embedFile("router/main.roc"),
    };
    if (std.mem.eql(u8, path, "/app/platform/Tools.roc")) return switch (self.role) {
        .worker => @embedFile("worker/Tools.roc"),
        .router => @embedFile("router/Tools.roc"),
    };
    return null;
}

fn read(ctx: ?*anyopaque, _: std.Io, path: []const u8, gpa: std.mem.Allocator) Io.ReadError![]u8 {
    return gpa.dupe(u8, content(ctx, path) orelse return error.FileNotFound);
}

fn readInto(ctx: ?*anyopaque, _: std.Io, path: []const u8, buf: []u8) Io.ReadError!usize {
    const bytes = content(ctx, path) orelse return error.FileNotFound;
    if (bytes.len > buf.len) return error.StreamTooLong;
    @memcpy(buf[0..bytes.len], bytes);
    return bytes.len;
}

fn exists(ctx: ?*anyopaque, _: std.Io, path: []const u8) bool {
    return content(ctx, path) != null;
}

fn stat(ctx: ?*anyopaque, _: std.Io, path: []const u8) Io.StatError!Io.FileInfo {
    const bytes = content(ctx, path) orelse return error.FileNotFound;
    return .{ .kind = .file, .size = bytes.len, .mtime_ns = 0 };
}

fn listDir(_: ?*anyopaque, _: std.Io, _: []const u8, _: std.mem.Allocator) Io.ListError![]Io.FileEntry {
    return error.FileNotFound;
}
