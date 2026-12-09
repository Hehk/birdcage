const std = @import("std");
const c = @import("native");
const dir_flags = c.O_DIRECTORY | c.O_RDONLY | c.O_CLOEXEC;

fn checked(n: anytype) !@TypeOf(n) {
    if (n < 0) return switch (c.__errno_location().*) {
        c.ENOENT => error.FileNotFound,
        c.EACCES, c.EPERM => error.AccessDenied,
        else => error.InvalidPath,
    };
    return n;
}

fn cstr(a: std.mem.Allocator, s: []const u8) ![:0]u8 {
    if (std.mem.indexOfScalar(u8, s, 0) != null) return error.EmbeddedNul;
    return a.dupeSentinel(u8, s, 0);
}

pub fn message(e: anyerror) []const u8 {
    return switch (e) {
        error.FileNotFound => "No such file or directory",
        error.AccessDenied => "Permission denied",
        else => @errorName(e),
    };
}

fn relative(p: []const u8) !void {
    if (p.len == 0 or p[0] == '/') return error.InvalidPath;
    var it = std.mem.tokenizeScalar(u8, p, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.InvalidPath;
    }
}
fn beneath(
    a: std.mem.Allocator,
    dir: c_int,
    path: []const u8,
    flags: c_int,
) !std.Io.File {
    const z = try cstr(a, path);
    defer a.free(z);
    const how = c.struct_open_how{
        .flags = @intCast(flags),
        .resolve = c.RESOLVE_BENEATH |
            c.RESOLVE_NO_SYMLINKS |
            c.RESOLVE_NO_XDEV,
    };
    const fd = try checked(c.syscall(
        c.SYS_openat2,
        @as(c_long, dir),
        z.ptr,
        &how,
        @as(usize, @sizeOf(@TypeOf(how))),
    ));
    return .{
        .flags = .{ .nonblocking = flags & c.O_NONBLOCK != 0 },
        .handle = @intCast(fd),
    };
}
pub fn read(a: std.mem.Allocator, io: std.Io, directory: []const u8, path: []const u8, limit: usize) ![]const u8 {
    try relative(path);
    const root = try std.Io.Dir.cwd().openDir(io, directory, .{ .follow_symlinks = false });
    defer root.close(io);
    const flags = c.O_RDONLY | c.O_CLOEXEC | c.O_NONBLOCK;
    const f = try beneath(a, root.handle, path, flags);
    defer f.close(io);
    if ((try f.stat(io)).kind != .file) return error.InvalidPath;
    var buf: [4096]u8 = undefined;
    var r = f.readerStreaming(io, &buf);
    const bytes = try r.interface.allocRemaining(a, .limited(limit));
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
    return bytes;
}
pub fn write(
    a: std.mem.Allocator,
    io: std.Io,
    directory: []const u8,
    path: []const u8,
    s: []const u8,
) !void {
    try relative(path);
    const basename = std.fs.path.basename(path);
    if (path[path.len - 1] == '/' or std.mem.eql(u8, basename, ".")) {
        return error.InvalidPath;
    }
    const root = try std.Io.Dir.cwd().openDir(io, directory, .{ .follow_symlinks = false });
    defer root.close(io);
    const dirname = std.fs.path.dirname(path) orelse ".";
    const parent = try beneath(a, root.handle, dirname, dir_flags);
    defer parent.close(io);
    const name = try cstr(a, basename);
    defer a.free(name);
    var st: c.struct_stat = undefined;
    if (c.fstatat(parent.handle, name, &st, c.AT_SYMLINK_NOFOLLOW) == 0) {
        if ((st.st_mode & c.S_IFMT) != c.S_IFREG) return error.InvalidPath;
    } else if (c.__errno_location().* != c.ENOENT) {
        _ = try checked(@as(c_int, -1));
    }
    var buf: [64]u8 = undefined;
    var nonce: [16]u8 = undefined;
    try io.randomSecure(&nonce);
    const tmp = try std.fmt.bufPrintSentinel(
        &buf,
        ".birdcage-write-{x}",
        .{@as(u128, @bitCast(nonce))},
        0,
    );
    const flags = c.O_WRONLY | c.O_CLOEXEC | c.O_CREAT | c.O_EXCL;
    const f = std.Io.File{
        .flags = .{ .nonblocking = false },
        .handle = try checked(
            c.openat(parent.handle, tmp, flags, @as(c_uint, 0o600)),
        ),
    };
    defer f.close(io);
    errdefer _ = c.unlinkat(parent.handle, tmp, 0);
    try f.writeStreamingAll(io, s);
    try f.sync(io);
    _ = try checked(c.renameat(parent.handle, tmp, parent.handle, name));
    try parent.sync(io);
}
