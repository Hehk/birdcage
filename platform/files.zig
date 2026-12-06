const std = @import("std");
const h = @import("common.zig");
const c = @import("native");
const Unit = h.abi.FileCreate_dir_allResult;
const dir_flags = c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC;
// A deferred close can yield before reporting an error. Save errno on stack.
fn checked(err: *c_int, n: anytype) !@TypeOf(n) {
    if (n < 0) {
        err.* = c.__errno_location().*;
        return error.Syscall;
    }
    return n;
}
fn failed(err: *c_int, comptime T: type, e: anyerror) T {
    const code = if (e == error.Syscall) err.* else 0;
    const kind: @FieldType(h.abi.FileCreate_dir_allErr, "kind") = switch (code) {
        c.ENOENT => .not_found,
        c.EACCES, c.EPERM => .permission_denied,
        c.EEXIST => .already_exists,
        c.EWOULDBLOCK => .would_block,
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
    return h.fail(T, h.abi.FileCreate_dir_allErr{
        .kind = kind,
        .os_code = if (code != 0)
            .{ .tag = .OsCode, .payload = .{ .os_code = code } }
        else
            .{ .tag = .NoOsCode, .payload = .{ .no_os_code = .{} } },
        .detail = h.str(if (code != 0)
            std.mem.span(c.strerror(code))
        else
            @errorName(e)),
    });
}
fn open(
    err: *c_int,
    path: []const u8,
    flags: c_int,
    mode: c_uint,
) !std.Io.File {
    const z = try h.cstr(path);
    defer h.A.free(z);
    return .{
        .flags = .{ .nonblocking = false },
        .handle = try checked(err, c.open(z, flags | c.O_CLOEXEC, mode)),
    };
}
fn mkdirs(err: *c_int, path: []const u8) !void {
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next() != null) {
        const prefix = try h.cstr(path[0..it.index]);
        defer h.A.free(prefix);
        if (c.mkdir(prefix, 0o700) != 0) {
            if (c.__errno_location().* != c.EEXIST) {
                _ = try checked(err, @as(c_int, -1));
            }
            const f = try open(err, prefix, dir_flags, 0);
            f.close(h.io);
        }
    }
}
export fn roc_file_create_dir_all(p: h.Str) Unit {
    var errno_value: c_int = 0;
    const err = &errno_value;
    defer p.decref(&h.host);
    mkdirs(err, p.asSlice()) catch |e| return failed(err, Unit, e);
    return h.ok(Unit, .{});
}
export fn roc_file_lock_until_exit(p: h.Str) Unit {
    var errno_value: c_int = 0;
    const err = &errno_value;
    defer p.decref(&h.host);
    const flags = c.O_CREAT | c.O_RDWR | c.O_NOFOLLOW;
    const f = open(err, p.asSlice(), flags, 0o600) catch |e|
        return failed(err, Unit, e);
    _ = checked(err, c.flock(f.handle, c.LOCK_EX | c.LOCK_NB)) catch |e| {
        f.close(h.io);
        return failed(err, Unit, e);
    };
    // Keep the descriptor open until exit. Never unlink the lock file.
    return h.ok(Unit, .{});
}
