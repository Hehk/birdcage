const std = @import("std");
const h = @import("common.zig");
const c = @import("native");
const workspace = @import("codemode/workspace.zig");

const WorkspaceResult = h.abi.WorkspaceReadResult;

export fn roc_workspace_read(root: h.Str, path: h.Str) WorkspaceResult {
    defer path.decref(&h.host);
    return workspaceOp(root, .{ .read = path.asSlice() });
}

export fn roc_workspace_write(root: h.Str, path: h.Str, content: h.Str) WorkspaceResult {
    defer path.decref(&h.host);
    defer content.decref(&h.host);
    return workspaceOp(root, .{ .write = .{ .path = path.asSlice(), .content = content.asSlice() } });
}

export fn roc_workspace_edit(root: h.Str, path: h.Str, old: h.Str, new: h.Str) WorkspaceResult {
    defer path.decref(&h.host);
    defer old.decref(&h.host);
    defer new.decref(&h.host);
    return workspaceOp(root, .{ .edit = .{ .path = path.asSlice(), .oldText = old.asSlice(), .newText = new.asSlice() } });
}

export fn roc_workspace_bash(root: h.Str, command: h.Str) WorkspaceResult {
    defer command.decref(&h.host);
    return workspaceOp(root, .{ .bash = command.asSlice() });
}

fn workspaceOp(root: h.Str, operation: workspace.Operation) WorkspaceResult {
    defer root.decref(&h.host);
    var arena = std.heap.ArenaAllocator.init(h.A);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = workspace.execute(a, h.io, root.asSlice(), operation) catch |err|
        return h.fail(WorkspaceResult, h.str(workspace.message(err)));
    const limit = @import("codemode/wasm.zig").max_tool_bytes;
    if (bytes.len <= limit) return h.ok(WorkspaceResult, h.str(bytes));
    if (operation != .bash) return h.fail(WorkspaceResult, h.str("File exceeds the 16 KiB Wasm tool limit"));
    const suffix = "\n[output truncated]";
    var end = limit - suffix.len;
    while ((bytes[end] & 0xc0) == 0x80) end -= 1;
    const truncated = std.mem.concat(a, u8, &.{ bytes[0..end], suffix }) catch
        return h.fail(WorkspaceResult, h.str("OutOfMemory"));
    return h.ok(WorkspaceResult, h.str(truncated));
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
fn failed(comptime T: type, err: *c_int, e: anyerror) T {
    const code = if (e == error.Syscall) err.* else 0;
    const kind: @FieldType(h.abi.FileCreate_dir_allErr, "kind") = switch (code) {
        c.ENOENT => .not_found,
        c.EACCES, c.EPERM => .permission_denied,
        c.EEXIST => .already_exists,
        c.EWOULDBLOCK => .would_block,
        c.EINVAL => .invalid_input,
        c.ENOMEM => .out_of_memory,
        else => switch (e) {
            error.EmbeddedNul => .invalid_input,
            error.PathAlreadyExists => .already_exists,
            error.InvalidUtf8, error.NotRegularFile, error.FileTooBig, error.StreamTooLong => .invalid_data,
            else => .other,
        },
    };
    return h.fail(T, @as(@FieldType(@FieldType(T, "payload"), "err"), .{
        .kind = kind,
        .os_code = if (code != 0)
            .{ .tag = .OsCode, .payload = .{ .os_code = code } }
        else
            .{ .tag = .NoOsCode, .payload = .{ .no_os_code = .{} } },
        .detail = h.str(if (code != 0)
            std.mem.span(c.strerror(code))
        else
            @errorName(e)),
    }));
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
    mkdirs(err, p.asSlice()) catch |e| return failed(Unit, err, e);
    return h.ok(Unit, .{});
}
export fn roc_file_lock_until_exit(p: h.Str) Unit {
    var errno_value: c_int = 0;
    const err = &errno_value;
    defer p.decref(&h.host);
    const flags = c.O_CREAT | c.O_RDWR | c.O_NOFOLLOW;
    const f = open(err, p.asSlice(), flags, 0o600) catch |e|
        return failed(Unit, err, e);
    _ = checked(err, c.flock(f.handle, c.LOCK_EX | c.LOCK_NB)) catch |e| {
        f.close(h.io);
        return failed(Unit, err, e);
    };
    // Keep the descriptor open until exit. Never unlink the lock file.
    return h.ok(Unit, .{});
}

const Text = h.abi.FileRead_synced_textResult;
const text_flags = c.O_NOFOLLOW | c.O_NONBLOCK;

export fn roc_file_read_synced_text(path: h.Str, max_bytes: u64) Text {
    defer path.decref(&h.host);
    var errno_value: c_int = 0;
    const bytes = readSynced(&errno_value, path.asSlice(), max_bytes) catch |e| return failed(Text, &errno_value, e);
    defer h.A.free(bytes);
    if (!std.unicode.utf8ValidateSlice(bytes)) return failed(Text, &errno_value, error.InvalidUtf8);
    return h.ok(Text, h.str(bytes));
}

const Bytes = h.abi.FileRead_synced_bytesResult;

export fn roc_file_read_synced_bytes(path: h.Str, max_bytes: u64) Bytes {
    defer path.decref(&h.host);
    var errno_value: c_int = 0;
    const bytes = readSynced(&errno_value, path.asSlice(), max_bytes) catch |e| return failed(Bytes, &errno_value, e);
    defer h.A.free(bytes);
    const result = h.Bytes.allocate(bytes.len, &h.host);
    if (result.elements_ptr) |ptr| @memcpy(ptr[0..bytes.len], bytes);
    return h.ok(Bytes, result);
}

fn readSynced(err: *c_int, path: []const u8, max_bytes: u64) ![]u8 {
    const file = try open(err, path, c.O_RDONLY | text_flags, 0);
    defer file.close(h.io);
    if ((try file.stat(h.io)).kind != .file) return error.NotRegularFile;
    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(h.io, &buffer);
    const bytes = try reader.interface.allocRemaining(h.A, .limited(@intCast(max_bytes)));
    errdefer h.A.free(bytes);
    try syncFileAndParent(err, file, path);
    return bytes;
}

export fn roc_file_create_synced(path: h.Str, bytes: h.Bytes) Unit {
    defer path.decref(&h.host);
    defer bytes.decref(&h.host);
    var errno_value: c_int = 0;
    createSynced(&errno_value, path.asSlice(), bytes.items()) catch |e| return failed(Unit, &errno_value, e);
    return h.ok(Unit, .{});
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

export fn roc_file_append_synced(path: h.Str, text: h.Str, max_bytes: u64) Unit {
    defer path.decref(&h.host);
    defer text.decref(&h.host);
    var errno_value: c_int = 0;
    appendSynced(&errno_value, path.asSlice(), text.asSlice(), max_bytes) catch |e| return failed(Unit, &errno_value, e);
    return h.ok(Unit, .{});
}

fn appendSynced(err: *c_int, path: []const u8, bytes: []const u8, max_bytes: u64) !void {
    if (bytes.len > max_bytes) return error.FileTooBig;
    const file = try open(err, path, c.O_WRONLY | c.O_CREAT | c.O_APPEND | text_flags, 0o600);
    defer file.close(h.io);
    const info = try file.stat(h.io);
    if (info.kind != .file) return error.NotRegularFile;
    if (info.size > max_bytes - bytes.len) return error.FileTooBig;
    try file.writeStreamingAll(h.io, bytes);
    try syncFileAndParent(err, file, path);
}

fn syncFileAndParent(err: *c_int, file: std.Io.File, path: []const u8) !void {
    try file.sync(h.io);
    const dir = try open(err, std.fs.path.dirname(path) orelse ".", dir_flags, 0);
    defer dir.close(h.io);
    try dir.sync(h.io);
}
