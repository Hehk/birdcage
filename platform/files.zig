const std = @import("std");
const h = @import("common.zig");
const c = @import("native");
const Unit = h.abi.FileAppendResult;
const Text = h.abi.FileReadResult;
const Names = h.abi.FileList_filesResult;
const dir_flags = c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC;
threadlocal var last_errno: c_int = 0;
fn checked(n: anytype) !@TypeOf(n) {
    if (n < 0) {
        last_errno = c.__errno_location().*;
        return error.Syscall;
    }
    return n;
}
fn failed(comptime T: type, e: anyerror) T {
    const code = if (e == error.Syscall) last_errno else 0;
    const kind: @FieldType(h.abi.FileAppendErr, "kind") = switch (code) {
        c.ENOENT => .not_found,
        c.EACCES, c.EPERM => .permission_denied,
        c.EEXIST => .already_exists,
        c.EINVAL => .invalid_input,
        c.ENOMEM => .out_of_memory,
        else => switch (e) {
            error.FileNotFound => .not_found,
            error.AccessDenied => .permission_denied,
            error.InvalidPath, error.EmbeddedNul => .invalid_input,
            error.StreamTooLong, error.InvalidUtf8 => .invalid_data,
            else => .other,
        },
    };
    return h.fail(T, h.abi.FileAppendErr{
        .kind = kind,
        .os_code = if (code != 0) .{ .tag = .OsCode, .payload = .{ .os_code = code } } else .{ .tag = .NoOsCode, .payload = .{ .no_os_code = .{} } },
        .detail = h.str(if (code != 0) std.mem.span(c.strerror(code)) else @errorName(e)),
    });
}
fn open(path: []const u8, flags: c_int, mode: c_uint) !std.Io.File {
    const z = try h.cstr(path);
    defer h.A.free(z);
    return .{ .flags = .{ .nonblocking = false }, .handle = try checked(c.open(z, flags | c.O_CLOEXEC, mode)) };
}
fn readFile(f: std.Io.File, max: usize) !h.Str {
    var buffer: [4096]u8 = undefined;
    var reader = f.readerStreaming(h.io, &buffer);
    const bytes = try reader.interface.allocRemaining(h.A, .limited(max));
    defer h.A.free(bytes);
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
    return h.str(bytes);
}
export fn roc_file_read(p: h.Str) Text {
    defer p.decref(&h.host);
    h.leave();
    defer h.enter();
    const f = open(p.asSlice(), c.O_RDONLY, 0) catch |e| return failed(Text, e);
    defer f.close(h.io);
    return h.ok(Text, readFile(f, std.math.maxInt(usize)) catch |e| return failed(Text, e));
}
fn write(p: h.Str, s: h.Str, flags: c_int, mode: c_uint) Unit {
    defer p.decref(&h.host);
    defer s.decref(&h.host);
    h.leave();
    defer h.enter();
    const f = open(p.asSlice(), flags | c.O_WRONLY, mode) catch |e| return failed(Unit, e);
    defer f.close(h.io);
    f.writeStreamingAll(h.io, s.asSlice()) catch |e| return failed(Unit, e);
    return h.ok(Unit, .{});
}
export fn roc_file_write(p: h.Str, s: h.Str) Unit {
    return write(p, s, c.O_CREAT | c.O_TRUNC, 0o666);
}
export fn roc_file_create_new(p: h.Str, s: h.Str) Unit {
    return write(p, s, c.O_CREAT | c.O_EXCL, 0o600);
}
export fn roc_file_append(p: h.Str, s: h.Str) Unit {
    return write(p, s, c.O_APPEND, 0);
}
fn mkdirs(path: []const u8) !void {
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next() != null) {
        const prefix = try h.cstr(path[0..it.index]);
        defer h.A.free(prefix);
        if (c.mkdir(prefix, 0o700) != 0) {
            if (c.__errno_location().* != c.EEXIST) {
                _ = try checked(@as(c_int, -1));
            }
            const f = try open(prefix, dir_flags, 0);
            f.close(h.io);
        }
    }
}
export fn roc_file_create_dir_all(p: h.Str) Unit {
    defer p.decref(&h.host);
    h.leave();
    defer h.enter();
    mkdirs(p.asSlice()) catch |e| return failed(Unit, e);
    return h.ok(Unit, .{});
}
export fn roc_file_directory_path(p: h.Str) Text {
    defer p.decref(&h.host);
    h.leave();
    defer h.enter();
    const f = open(p.asSlice(), dir_flags | c.O_NOFOLLOW, 0) catch |e| return failed(Text, e);
    defer f.close(h.io);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = buf[0..(f.realPath(h.io, &buf) catch |e| return failed(Text, e))];
    if (!std.unicode.utf8ValidateSlice(path)) return failed(Text, error.InvalidUtf8);
    return h.ok(Text, h.str(path));
}
fn list(path: []const u8, kind: std.Io.File.Kind) !h.Strings {
    const f = try open(path, dir_flags, 0);
    defer f.close(h.io);
    const d: std.Io.Dir = .{ .handle = f.handle };
    var it = d.iterate();
    var names: std.ArrayList(h.Str) = .empty;
    defer names.deinit(h.A);
    errdefer for (names.items) |s| s.decref(&h.host);
    while (try it.next(h.io)) |entry| {
        if (entry.kind == kind and std.unicode.utf8ValidateSlice(entry.name)) {
            try names.ensureUnusedCapacity(h.A, 1);
            names.appendAssumeCapacity(h.str(entry.name));
        }
    }
    return h.Strings.fromSlice(names.items, &h.host);
}
fn entries(p: h.Str, kind: std.Io.File.Kind) Names {
    defer p.decref(&h.host);
    h.leave();
    defer h.enter();
    return h.ok(Names, list(p.asSlice(), kind) catch |e| return failed(Names, e));
}
export fn roc_file_list_files(p: h.Str) Names {
    return entries(p, .file);
}
export fn roc_file_list_directories(p: h.Str) Names {
    return entries(p, .directory);
}
fn relative(p: []const u8) !void {
    if (p.len == 0 or p[0] == '/') return error.InvalidPath;
    var it = std.mem.tokenizeScalar(u8, p, '/');
    while (it.next()) |part| if (std.mem.eql(u8, part, "..")) return error.InvalidPath;
}
fn beneath(dir: c_int, path: []const u8, flags: c_int) !std.Io.File {
    const z = try h.cstr(path);
    defer h.A.free(z);
    const how = c.struct_open_how{ .flags = @intCast(flags), .resolve = c.RESOLVE_BENEATH | c.RESOLVE_NO_SYMLINKS | c.RESOLVE_NO_XDEV };
    return .{ .flags = .{ .nonblocking = flags & c.O_NONBLOCK != 0 }, .handle = @intCast(try checked(c.syscall(c.SYS_openat2, @as(c_long, dir), z.ptr, &how, @as(usize, @sizeOf(@TypeOf(how)))))) };
}
fn readBeneath(root: []const u8, path: []const u8) !h.Str {
    try relative(path);
    const dir = try open(root, dir_flags | c.O_NOFOLLOW, 0);
    defer dir.close(h.io);
    const f = try beneath(dir.handle, path, c.O_RDONLY | c.O_CLOEXEC | c.O_NONBLOCK);
    defer f.close(h.io);
    if ((try f.stat(h.io)).kind != .file) return error.InvalidPath;
    return readFile(f, 64 * 1024);
}
export fn roc_file_read_beneath(root: h.Str, p: h.Str) Text {
    defer root.decref(&h.host);
    defer p.decref(&h.host);
    h.leave();
    defer h.enter();
    return h.ok(Text, readBeneath(root.asSlice(), p.asSlice()) catch |e| return failed(Text, e));
}
fn writeBeneath(root: []const u8, path: []const u8, s: []const u8) !void {
    try relative(path);
    if (path[path.len - 1] == '/' or std.mem.eql(u8, std.fs.path.basename(path), ".")) return error.InvalidPath;
    const dir = try open(root, dir_flags | c.O_NOFOLLOW, 0);
    defer dir.close(h.io);
    const parent = try beneath(dir.handle, std.fs.path.dirname(path) orelse ".", dir_flags);
    defer parent.close(h.io);
    const name = try h.cstr(std.fs.path.basename(path));
    defer h.A.free(name);
    var st: c.struct_stat = undefined;
    if (c.fstatat(parent.handle, name, &st, c.AT_SYMLINK_NOFOLLOW) == 0) {
        if ((st.st_mode & c.S_IFMT) != c.S_IFREG) return error.InvalidPath;
    } else if (c.__errno_location().* != c.ENOENT) {
        _ = try checked(@as(c_int, -1));
    }
    var buf: [64]u8 = undefined;
    var nonce: [16]u8 = undefined;
    try h.io.randomSecure(&nonce);
    const tmp = try std.fmt.bufPrintSentinel(&buf, ".birdcage-write-{x}", .{@as(u128, @bitCast(nonce))}, 0);
    const f = std.Io.File{ .flags = .{ .nonblocking = false }, .handle = try checked(c.openat(parent.handle, tmp, c.O_WRONLY | c.O_CLOEXEC | c.O_CREAT | c.O_EXCL, @as(c_uint, 0o600))) };
    defer f.close(h.io);
    errdefer _ = c.unlinkat(parent.handle, tmp, 0);
    try f.writeStreamingAll(h.io, s);
    _ = try checked(c.renameat(parent.handle, tmp, parent.handle, name));
}
export fn roc_file_write_beneath(root: h.Str, p: h.Str, s: h.Str) Unit {
    defer root.decref(&h.host);
    defer p.decref(&h.host);
    defer s.decref(&h.host);
    h.leave();
    defer h.enter();
    writeBeneath(root.asSlice(), p.asSlice(), s.asSlice()) catch |e| return failed(Unit, e);
    return h.ok(Unit, .{});
}
