const std = @import("std");
const c = @import("native");
const shell = @import("bash.zig");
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

pub fn dispatch(a: std.mem.Allocator, io: std.Io, workspace: []const u8, kind: @import("guest_pipe").Kind, payload: []const u8) ![]const u8 {
    const root = try std.Io.Dir.cwd().openDir(io, workspace, .{ .follow_symlinks = false });
    defer root.close(io);
    if (kind == .read) return read(a, io, root, payload);
    const Request = union(enum) {
        write: struct { path: []const u8, content: []const u8 },
        edit: struct { path: []const u8, oldText: []const u8, newText: []const u8 },
        bash: []const u8,
    };
    const req = std.json.parseFromSliceLeaky(Request, a, payload, .{}) catch return error.InvalidWorkspaceRequest;
    switch (req) {
        .write => |w| {
            try write(a, io, root, w.path, w.content);
            return std.fmt.allocPrint(a, "Wrote {s}", .{w.path});
        },
        .edit => |e| {
            const content = try read(a, io, root, e.path);
            if (e.oldText.len == 0) return error.EmptyOldText;
            const at = std.mem.indexOf(u8, content, e.oldText) orelse return error.NoMatch;
            if (std.mem.indexOf(u8, content[at + 1 ..], e.oldText) != null) return error.MultipleMatches;
            try write(a, io, root, e.path, try std.mem.concat(a, u8, &.{ content[0..at], e.newText, content[at + e.oldText.len ..] }));
            return std.fmt.allocPrint(a, "Edited {s}", .{e.path});
        },
        .bash => |command| {
            var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const n = try root.realPath(io, &path);
            return shell.run(a, io, path[0..n], command);
        },
    }
}

pub fn message(e: anyerror) []const u8 {
    return switch (e) {
        error.EmptyOldText => "oldText must not be empty",
        error.NoMatch => "oldText not found",
        error.MultipleMatches => "oldText matches more than once",
        error.InvalidWorkspaceRequest => "Invalid workspace request",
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
fn read(a: std.mem.Allocator, io: std.Io, root: std.Io.Dir, path: []const u8) ![]const u8 {
    try relative(path);
    const flags = c.O_RDONLY | c.O_CLOEXEC | c.O_NONBLOCK;
    const f = try beneath(a, root.handle, path, flags);
    defer f.close(io);
    if ((try f.stat(io)).kind != .file) return error.InvalidPath;
    var buf: [4096]u8 = undefined;
    var r = f.readerStreaming(io, &buf);
    const bytes = try r.interface.allocRemaining(a, .limited(65536));
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
    return bytes;
}
fn write(
    a: std.mem.Allocator,
    io: std.Io,
    root: std.Io.Dir,
    path: []const u8,
    s: []const u8,
) !void {
    try relative(path);
    const basename = std.fs.path.basename(path);
    if (path[path.len - 1] == '/' or std.mem.eql(u8, basename, ".")) {
        return error.InvalidPath;
    }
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
    _ = try checked(c.renameat(parent.handle, tmp, parent.handle, name));
}
