const std = @import("std");
const h = @import("common.zig");
const c = @import("native");

export fn roc_file_read_beneath(root: h.Str, path: h.Str, limit: u64) h.abi.FileRead_beneathResult {
    const Result = h.abi.FileRead_beneathResult;
    defer root.decref(&h.host);
    defer path.decref(&h.host);
    var arena = std.heap.ArenaAllocator.init(h.A);
    defer arena.deinit();
    const bytes = readBeneath(arena.allocator(), h.io, root.asSlice(), path.asSlice(), @intCast(limit)) catch |err|
        return h.fail(Result, switch (err) {
            error.FileNotFound => .{ .tag = .NotFound, .payload = undefined },
            error.AccessDenied, error.PermissionDenied => .{ .tag = .PermissionDenied, .payload = undefined },
            error.InvalidPath, error.EmbeddedNul => .{ .tag = .InvalidPath, .payload = undefined },
            error.InvalidUtf8 => .{ .tag = .InvalidUtf8, .payload = undefined },
            error.StreamTooLong => .{ .tag = .FileTooBig, .payload = undefined },
            else => .{ .tag = .ReadFailed, .payload = .{ .read_failed = h.str(@errorName(err)) } },
        });
    return h.ok(Result, h.str(bytes));
}

export fn roc_file_replace_beneath(root: h.Str, path: h.Str, content: h.Str) h.abi.FileReplace_beneathResult {
    const Result = h.abi.FileReplace_beneathResult;
    defer root.decref(&h.host);
    defer path.decref(&h.host);
    defer content.decref(&h.host);
    replaceBeneath(h.A, h.io, root.asSlice(), path.asSlice(), content.asSlice()) catch |err|
        return h.fail(Result, switch (err) {
            error.FileNotFound => .{ .tag = .ParentNotFound, .payload = undefined },
            error.AccessDenied, error.PermissionDenied => .{ .tag = .PermissionDenied, .payload = undefined },
            error.InvalidPath, error.EmbeddedNul => .{ .tag = .InvalidPath, .payload = undefined },
            else => .{ .tag = .WriteFailed, .payload = .{ .write_failed = h.str(@errorName(err)) } },
        });
    return h.ok(Result, .{});
}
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
fn kindOrIo(comptime Kind: type, comptime tag: anytype) Kind {
    return if (@hasField(Kind, @tagName(tag))) tag else .io_failure;
}
fn failed(comptime T: type, err: *c_int, e: anyerror) T {
    const code = if (e == error.Syscall) err.* else 0;
    const Kind = @FieldType(h.Error(T), "kind");
    const reason = switch (code) {
        c.ENOENT => error.FileNotFound,
        c.EACCES, c.EPERM => error.AccessDenied,
        c.EEXIST => error.PathAlreadyExists,
        c.EINVAL => error.BadPathName,
        c.EWOULDBLOCK => error.WouldBlock,
        else => e,
    };
    const kind: Kind = switch (reason) {
        error.AccessDenied, error.PermissionDenied => .permission_denied,
        error.FileNotFound => kindOrIo(Kind, .not_found),
        error.PathAlreadyExists => kindOrIo(Kind, .already_exists),
        error.WouldBlock => kindOrIo(Kind, .already_locked),
        error.BadPathName, error.EmbeddedNul => kindOrIo(Kind, .invalid_input),
        error.InvalidUtf8 => kindOrIo(Kind, .invalid_utf8),
        error.InvalidLength => kindOrIo(Kind, .invalid_length),
        error.NotRegularFile => kindOrIo(Kind, .not_regular_file),
        error.FileTooBig, error.StreamTooLong => kindOrIo(Kind, .file_too_big),
        else => .io_failure,
    };
    return h.fail(T, .{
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
fn mkdirs(err: *c_int, path: []const u8, synced: bool) !void {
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
        // An earlier attempt may have created the entry without syncing it.
        if (synced) try syncParent(err, prefix);
    }
}

export fn roc_file_temp_dir(prefix: h.Str) h.abi.FileTemp_dirResult {
    const Result = h.abi.FileTemp_dirResult;
    defer prefix.decref(&h.host);
    var nonce: [16]u8 = undefined;
    var err: c_int = 0;
    h.io.randomSecure(&nonce) catch |e| return failed(Result, &err, e);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}{s}", .{ prefix.asSlice(), std.fmt.bytesToHex(nonce, .lower) }) catch |e| return failed(Result, &err, e);
    std.Io.Dir.cwd().createDir(h.io, path, .fromMode(0o700)) catch |e| return failed(Result, &err, e);
    return h.ok(Result, h.str(path));
}

export fn roc_file_remove_tree(path: h.Str) h.abi.FileRemove_treeResult {
    const Result = h.abi.FileRemove_treeResult;
    defer path.decref(&h.host);
    var err: c_int = 0;
    std.Io.Dir.cwd().deleteTree(h.io, path.asSlice()) catch |e| return failed(Result, &err, e);
    return h.ok(Result, .{});
}

export fn roc_file_real_path(path: h.Str) h.abi.FileReal_pathResult {
    const Result = h.abi.FileReal_pathResult;
    defer path.decref(&h.host);
    var err: c_int = 0;
    const resolved = std.Io.Dir.cwd().realPathFileAlloc(h.io, path.asSlice(), h.A) catch |e| return failed(Result, &err, e);
    defer h.A.free(resolved);
    if (!std.unicode.utf8ValidateSlice(resolved)) return failed(Result, &err, error.InvalidUtf8);
    return h.ok(Result, h.str(resolved));
}

export fn roc_file_write(path: h.Str, bytes: h.Bytes) h.abi.FileWriteResult {
    const Result = h.abi.FileWriteResult;
    defer path.decref(&h.host);
    defer bytes.decref(&h.host);
    var err: c_int = 0;
    std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = path.asSlice(), .data = bytes.items() }) catch |e| return failed(Result, &err, e);
    return h.ok(Result, .{});
}

export fn roc_file_create_dir_all(p: h.Str) Unit {
    return createDirAll(p, false);
}
export fn roc_file_create_dir_all_synced(p: h.Str) Unit {
    return createDirAll(p, true);
}
fn createDirAll(p: h.Str, synced: bool) Unit {
    var errno_value: c_int = 0;
    const err = &errno_value;
    defer p.decref(&h.host);
    mkdirs(err, p.asSlice(), synced) catch |e| return failed(Unit, err, e);
    return h.ok(Unit, .{});
}
export fn roc_file_lock_until_exit(p: h.Str) h.abi.FileLock_until_exitResult {
    const Result = h.abi.FileLock_until_exitResult;
    var errno_value: c_int = 0;
    const err = &errno_value;
    defer p.decref(&h.host);
    const flags = c.O_CREAT | c.O_RDWR | c.O_NOFOLLOW;
    const f = open(err, p.asSlice(), flags, 0o600) catch |e|
        return failed(Result, err, e);
    _ = checked(err, c.flock(f.handle, c.LOCK_EX | c.LOCK_NB)) catch |e| {
        f.close(h.io);
        return failed(Result, err, e);
    };
    // Keep the descriptor open until exit. Never unlink the lock file.
    return h.ok(Result, .{});
}

const synced_file_flags = c.O_NOFOLLOW | c.O_NONBLOCK;

const Bytes = h.abi.FileRead_synced_bytesResult;

export fn roc_file_read_synced_bytes(path: h.Str, max_bytes: u64) Bytes {
    return readBytes(path, max_bytes, true);
}

export fn roc_file_read_bytes(path: h.Str, max_bytes: u64) Bytes {
    return readBytes(path, max_bytes, false);
}

fn readBytes(path: h.Str, max_bytes: u64, sync: bool) Bytes {
    defer path.decref(&h.host);
    var errno_value: c_int = 0;
    const bytes = readRegular(&errno_value, path.asSlice(), max_bytes, sync) catch |e| return failed(Bytes, &errno_value, e);
    defer h.A.free(bytes);
    return h.ok(Bytes, h.Bytes.fromSlice(bytes, &h.host));
}

fn readRegular(err: *c_int, path: []const u8, max_bytes: u64, sync: bool) ![]u8 {
    const file = try open(err, path, c.O_RDONLY | synced_file_flags, 0);
    defer file.close(h.io);
    if ((try file.stat(h.io)).kind != .file) return error.NotRegularFile;
    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(h.io, &buffer);
    const bytes = try reader.interface.allocRemaining(h.A, .limited(@intCast(max_bytes)));
    errdefer h.A.free(bytes);
    if (sync) try syncFileAndParent(err, file, path);
    return bytes;
}

export fn roc_file_create_synced(path: h.Str, bytes: h.Bytes) h.abi.FileCreate_syncedResult {
    const Result = h.abi.FileCreate_syncedResult;
    defer path.decref(&h.host);
    defer bytes.decref(&h.host);
    var errno_value: c_int = 0;
    createSynced(&errno_value, path.asSlice(), bytes.items()) catch |e| return failed(Result, &errno_value, e);
    return h.ok(Result, .{});
}

fn createSynced(err: *c_int, path: []const u8, bytes: []const u8) !void {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.EmbeddedNul;
    const dir = try open(err, std.fs.path.dirname(path) orelse ".", dir_flags, 0);
    defer dir.close(h.io);
    var pending = try (std.Io.Dir{ .handle = dir.handle }).createFileAtomic(h.io, std.fs.path.basename(path), .{ .permissions = .fromMode(0o600) });
    defer pending.deinit(h.io);
    try pending.file.writeStreamingAll(h.io, bytes);
    try pending.file.sync(h.io);
    try pending.link(h.io);
    try dir.sync(h.io);
}

export fn roc_file_append_synced(path: h.Str, text: h.Str, max_bytes: u64) h.abi.FileAppend_syncedResult {
    const Result = h.abi.FileAppend_syncedResult;
    defer path.decref(&h.host);
    defer text.decref(&h.host);
    var errno_value: c_int = 0;
    appendSynced(&errno_value, path.asSlice(), text.asSlice(), max_bytes) catch |e| return failed(Result, &errno_value, e);
    return h.ok(Result, .{});
}

fn appendSynced(err: *c_int, path: []const u8, bytes: []const u8, max_bytes: u64) !void {
    if (bytes.len > max_bytes) return error.FileTooBig;
    const file = try open(err, path, c.O_WRONLY | c.O_CREAT | c.O_APPEND | synced_file_flags, 0o600);
    defer file.close(h.io);
    const info = try file.stat(h.io);
    if (info.kind != .file) return error.NotRegularFile;
    if (info.size > max_bytes - bytes.len) return error.FileTooBig;
    try file.writeStreamingAll(h.io, bytes);
    try syncFileAndParent(err, file, path);
}

export fn roc_file_shrink_synced(path: h.Str, length: u64) h.abi.FileShrink_syncedResult {
    const Result = h.abi.FileShrink_syncedResult;
    defer path.decref(&h.host);
    var errno_value: c_int = 0;
    shrinkSynced(&errno_value, path.asSlice(), length) catch |e| return failed(Result, &errno_value, e);
    return h.ok(Result, .{});
}

fn shrinkSynced(err: *c_int, path: []const u8, length: u64) !void {
    const file = try open(err, path, c.O_WRONLY | synced_file_flags, 0);
    defer file.close(h.io);
    const info = try file.stat(h.io);
    if (info.kind != .file) return error.NotRegularFile;
    if (length > info.size) return error.InvalidLength;
    try file.setLength(h.io, length);
    try syncFileAndParent(err, file, path);
}

fn syncFileAndParent(err: *c_int, file: std.Io.File, path: []const u8) !void {
    try file.sync(h.io);
    try syncParent(err, path);
}

fn syncParent(err: *c_int, path: []const u8) !void {
    const dir = try open(err, std.fs.path.dirname(path) orelse ".", dir_flags, 0);
    defer dir.close(h.io);
    try dir.sync(h.io);
}

fn checkedBeneath(n: anytype) !@TypeOf(n) {
    if (n < 0) return switch (c.__errno_location().*) {
        c.ENOENT => error.FileNotFound,
        c.EACCES, c.EPERM => error.AccessDenied,
        c.ELOOP, c.EXDEV, c.ENOTDIR, c.ENAMETOOLONG => error.InvalidPath,
        else => error.FileSystem,
    };
    return n;
}

fn cstr(a: std.mem.Allocator, s: []const u8) ![:0]u8 {
    if (std.mem.indexOfScalar(u8, s, 0) != null) return error.EmbeddedNul;
    return a.dupeSentinel(u8, s, 0);
}

fn relative(p: []const u8) !void {
    if (p.len == 0 or p[0] == '/') return error.InvalidPath;
    var it = std.mem.tokenizeScalar(u8, p, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.InvalidPath;
    }
}

fn openBeneath(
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
    const fd = try checkedBeneath(c.syscall(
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

fn readBeneath(a: std.mem.Allocator, io: std.Io, directory: []const u8, path: []const u8, limit: usize) ![]const u8 {
    try relative(path);
    const root = try std.Io.Dir.cwd().openDir(io, directory, .{ .follow_symlinks = false });
    defer root.close(io);
    const flags = c.O_RDONLY | c.O_CLOEXEC | c.O_NONBLOCK;
    const f = try openBeneath(a, root.handle, path, flags);
    defer f.close(io);
    if ((try f.stat(io)).kind != .file) return error.InvalidPath;
    var buf: [4096]u8 = undefined;
    var r = f.readerStreaming(io, &buf);
    const bytes = try r.interface.allocRemaining(a, .limited(limit));
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
    return bytes;
}

fn replaceBeneath(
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
    const parent = try openBeneath(a, root.handle, dirname, dir_flags);
    defer parent.close(io);
    const name = try cstr(a, basename);
    defer a.free(name);
    var st: c.struct_stat = undefined;
    if (c.fstatat(parent.handle, name, &st, c.AT_SYMLINK_NOFOLLOW) == 0) {
        if ((st.st_mode & c.S_IFMT) != c.S_IFREG) return error.InvalidPath;
    } else if (c.__errno_location().* != c.ENOENT) {
        _ = try checkedBeneath(@as(c_int, -1));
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
        .handle = try checkedBeneath(
            c.openat(parent.handle, tmp, flags, @as(c_uint, 0o600)),
        ),
    };
    defer f.close(io);
    errdefer _ = c.unlinkat(parent.handle, tmp, 0);
    try f.writeStreamingAll(io, s);
    try f.sync(io);
    _ = try checkedBeneath(c.renameat(parent.handle, tmp, parent.handle, name));
    try parent.sync(io);
}
