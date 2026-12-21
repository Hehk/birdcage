const std = @import("std");
const h = @import("common.zig");
const abi = h.abi;
const c = @import("native");
const Unit = abi.SqliteCloseResult;
const Id = abi.SqliteOpenResult;
const StatementUnit = abi.SqliteBindResult;
const Value = abi.SqliteRowOk;
const Stmt = struct { ptr: *c.sqlite3_stmt, row: bool = false };
// A BUSY retry yields without a transaction. Other tasks can use the
// connection, but cannot close it while a retry holds its pointer.
var waiting: std.AutoHashMapUnmanaged(u64, usize) = .empty;
var connections: std.AutoHashMapUnmanaged(u64, *c.sqlite3) = .empty;
var statements: std.AutoHashMapUnmanaged(u64, Stmt) = .empty;
var next: u64 = 0;
fn insert(map: anytype, value: anytype) u64 {
    const id = next;
    next += 1;
    map.put(h.A, id, value) catch @panic("out of memory");
    return id;
}
fn invalid(comptime T: type, comptime tag: @FieldType(h.Error(T), "tag")) T {
    return h.fail(T, .{
        .tag = tag,
        .payload = undefined,
    });
}
fn failure(comptime T: type, code: c_int, msg: []const u8) T {
    const info = abi.SqliteOpenErr{ .code = code, .detail = h.str(msg) };
    if (T == Id) return h.fail(T, info);
    return h.fail(T, .{
        .tag = .SqliteError,
        .payload = .{ .sqlite_error = info },
    });
}
fn status(comptime T: type, code: c_int) T {
    return failure(T, code, std.mem.span(c.sqlite3_errstr(code)));
}
fn unit(comptime T: type, code: c_int) T {
    return if (code == c.SQLITE_OK) h.ok(T, .{}) else status(T, code);
}
export fn roc_sqlite_version() h.Str {
    return h.str(std.mem.span(c.sqlite3_libversion()));
}
fn privacyFailure(path: []const u8, operation: []const u8, detail: []const u8) Id {
    const msg = std.fmt.allocPrint(h.A, "{s} {s}: {s}", .{ operation, path, detail }) catch
        return status(Id, c.SQLITE_NOMEM);
    defer h.A.free(msg);
    return failure(Id, c.SQLITE_CANTOPEN, msg);
}
fn fileFailure(path: []const u8, operation: []const u8, err: c_int) Id {
    return privacyFailure(path, operation, std.mem.span(c.strerror(err)));
}
fn privateFile(path: [:0]const u8, create: bool) ?Id {
    const flags = c.O_RDONLY | c.O_NOFOLLOW | c.O_NONBLOCK | c.O_CLOEXEC;
    const fd = if (create)
        c.open(path.ptr, flags | c.O_CREAT, @as(c_uint, 0o600))
    else
        c.open(path.ptr, flags);
    if (fd < 0) {
        const err = c.__errno_location().*;
        if (!create and err == c.ENOENT) return null;
        return fileFailure(path, "open", err);
    }
    defer _ = c.close(fd);
    var st: c.struct_stat = undefined;
    if (c.fstat(fd, &st) != 0) return fileFailure(path, "stat", c.__errno_location().*);
    if ((st.st_mode & c.S_IFMT) != c.S_IFREG or st.st_uid != c.geteuid() or st.st_nlink != 1)
        return privacyFailure(path, "validate", "expected a regular file owned by the effective user with one link");
    const mode = st.st_mode & 0o7777;
    const owner_mode = mode & 0o700;
    if (mode != owner_mode and c.fchmod(fd, owner_mode) != 0)
        return fileFailure(path, "restrict permissions on", c.__errno_location().*);
    return null;
}
export fn roc_sqlite_open(path: h.Str) Id {
    defer path.decref(&h.host);
    const s = h.cstr(path.asSlice()) catch return status(Id, c.SQLITE_MISUSE);
    defer h.A.free(s);
    const temporary = s.len == 0 or std.mem.eql(u8, s, ":memory:");
    if (!temporary) {
        // Closing a separate descriptor could drop an active SQLite connection's POSIX locks.
        if (connections.count() != 0) return failure(Id, c.SQLITE_BUSY, "a SQLite connection is already open");
        if (std.mem.startsWith(u8, s, "file:")) return failure(Id, c.SQLITE_MISUSE, "SQLite URI filenames are not supported");
        if (privateFile(s, true)) |err| return err;
        for ([_][]const u8{ "-wal", "-shm", "-journal" }) |suffix| {
            const sidecar = std.fmt.allocPrintSentinel(h.A, "{s}{s}", .{ s, suffix }, 0) catch
                return status(Id, c.SQLITE_NOMEM);
            defer h.A.free(sidecar);
            if (privateFile(sidecar, false)) |err| return err;
        }
    }
    var db: ?*c.sqlite3 = null;
    const rc = if (temporary)
        c.sqlite3_open(s.ptr, &db)
    else
        c.sqlite3_open_v2(s.ptr, &db, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_NOFOLLOW, null);
    if (rc != c.SQLITE_OK) {
        defer _ = c.sqlite3_close(db);
        return status(Id, rc);
    }
    _ = c.sqlite3_extended_result_codes(db, 1);
    _ = c.sqlite3_busy_timeout(db, 0);
    return h.ok(Id, insert(&connections, db.?));
}
export fn roc_sqlite_begin_immediate(id: u64) Unit {
    return retryBusy(id, "BEGIN IMMEDIATE");
}
export fn roc_sqlite_enable_wal(id: u64) Unit {
    return retryBusy(id, "PRAGMA journal_mode = WAL");
}
fn retryBusy(id: u64, sql: [*:0]const u8) Unit {
    const db = connections.get(id) orelse
        return invalid(Unit, .InvalidConnection);
    const entry = waiting.getOrPut(h.A, id) catch
        return status(Unit, c.SQLITE_NOMEM);
    if (!entry.found_existing) entry.value_ptr.* = 0;
    entry.value_ptr.* += 1;
    defer {
        const count = waiting.getPtr(id).?;
        count.* -= 1;
        if (count.* == 0) _ = waiting.remove(id);
    }
    const deadline = std.Io.Clock.awake.now(h.io).addDuration(
        .fromMilliseconds(2000),
    );
    while (true) {
        const rc = c.sqlite3_exec(db, sql, null, null, null);
        if (rc != c.SQLITE_BUSY and rc != c.SQLITE_BUSY_RECOVERY) {
            return unit(Unit, rc);
        }
        const left = std.Io.Clock.awake.now(h.io).durationTo(deadline);
        if (left.nanoseconds <= 0) return unit(Unit, rc);
        const delay_ns = @min(left.nanoseconds, 10 * std.time.ns_per_ms);
        h.io.sleep(.fromNanoseconds(delay_ns), .awake) catch unreachable;
    }
}
export fn roc_sqlite_close(id: u64) Unit {
    const db = connections.get(id) orelse
        return invalid(Unit, .InvalidConnection);
    if (waiting.contains(id)) return status(Unit, c.SQLITE_BUSY);
    const rc = c.sqlite3_close(db);
    if (rc == c.SQLITE_OK) _ = connections.remove(id);
    return unit(Unit, rc);
}
export fn roc_sqlite_exec(id: u64, sql: h.Str) Unit {
    defer sql.decref(&h.host);
    const db = connections.get(id) orelse
        return invalid(Unit, .InvalidConnection);
    const s = h.cstr(sql.asSlice()) catch return status(Unit, c.SQLITE_MISUSE);
    defer h.A.free(s);
    const rc = c.sqlite3_exec(db, s.ptr, null, null, null);
    if (rc == c.SQLITE_OK) return unit(Unit, rc);
    return failure(Unit, rc, std.mem.span(c.sqlite3_errmsg(db)));
}
export fn roc_sqlite_prepare(id: u64, sql: h.Str) abi.SqlitePrepareResult {
    const T = abi.SqlitePrepareResult;
    defer sql.decref(&h.host);
    const db = connections.get(id) orelse return invalid(T, .InvalidConnection);
    const s = h.cstr(sql.asSlice()) catch return status(T, c.SQLITE_MISUSE);
    defer h.A.free(s);
    var stmt: ?*c.sqlite3_stmt = null;
    var tail: [*c]const u8 = null;
    const rc = c.sqlite3_prepare_v2(db, s.ptr, -1, &stmt, &tail);
    if (rc != c.SQLITE_OK) {
        return failure(T, rc, std.mem.span(c.sqlite3_errmsg(db)));
    }
    if (stmt == null or
        std.mem.trim(u8, std.mem.span(tail), &std.ascii.whitespace).len != 0)
    {
        _ = c.sqlite3_finalize(stmt);
        return failure(T, c.SQLITE_MISUSE, "expected one SQL statement");
    }
    return h.ok(T, insert(&statements, Stmt{ .ptr = stmt.? }));
}
export fn roc_sqlite_bind(id: u64, index: i32, value: Value) StatementUnit {
    defer value.decref(&h.host);
    const stmt = statements.get(id) orelse return invalid(StatementUnit, .InvalidStatement);
    const transient: c.sqlite3_destructor_type = @ptrFromInt(std.math.maxInt(usize));
    return unit(StatementUnit, switch (value.tag) {
        .Null => c.sqlite3_bind_null(stmt.ptr, index),
        .Integer => c.sqlite3_bind_int64(stmt.ptr, index, value.payload.integer),
        .Real => c.sqlite3_bind_double(stmt.ptr, index, value.payload.real),
        .Text => blk: {
            const s = value.payload.text.asSlice();
            break :blk c.sqlite3_bind_text64(stmt.ptr, index, s.ptr, s.len, transient, c.SQLITE_UTF8);
        },
        .Blob => blk: {
            const b = value.payload.blob.items();
            if (b.len == 0) break :blk c.sqlite3_bind_zeroblob(stmt.ptr, index, 0);
            break :blk c.sqlite3_bind_blob64(stmt.ptr, index, b.ptr, b.len, transient);
        },
    });
}
export fn roc_sqlite_step(id: u64) abi.SqliteStepResult {
    const T = abi.SqliteStepResult;
    const stmt = statements.get(id) orelse return invalid(T, .InvalidStatement);
    const rc = c.sqlite3_step(stmt.ptr);
    statements.getPtr(id).?.row = rc == c.SQLITE_ROW;
    return switch (rc) {
        c.SQLITE_ROW => h.ok(T, .row),
        c.SQLITE_DONE => h.ok(T, .done),
        else => failure(T, rc, std.mem.span(c.sqlite3_errmsg(c.sqlite3_db_handle(stmt.ptr)))),
    };
}
export fn roc_sqlite_row(id: u64) abi.SqliteRowResult {
    const T = abi.SqliteRowResult;
    const stmt = statements.get(id) orelse return invalid(T, .InvalidStatement);
    if (!stmt.row) return status(T, c.SQLITE_MISUSE);
    const row = abi.RocList(Value).allocate(@intCast(c.sqlite3_column_count(stmt.ptr)), &h.host);
    for (row.elements_ptr.?[0..row.length], 0..) |*cell, i| {
        cell.* = column(stmt.ptr, @intCast(i)) catch |err| {
            for (row.items()[0..i]) |v| v.decref(&h.host);
            row.decref(&h.host);
            return status(T, if (err == error.InvalidUtf8) c.SQLITE_MISMATCH else c.SQLITE_NOMEM);
        };
    }
    return h.ok(T, row);
}
fn column(stmt: *c.sqlite3_stmt, index: i32) !Value {
    return switch (c.sqlite3_column_type(stmt, index)) {
        c.SQLITE_NULL => .{ .tag = .Null, .payload = undefined },
        c.SQLITE_INTEGER => .{ .tag = .Integer, .payload = .{ .integer = c.sqlite3_column_int64(stmt, index) } },
        c.SQLITE_FLOAT => .{ .tag = .Real, .payload = .{ .real = c.sqlite3_column_double(stmt, index) } },
        c.SQLITE_TEXT => .{ .tag = .Text, .payload = .{ .text = try textColumn(stmt, index) } },
        c.SQLITE_BLOB => blk: {
            const ptr = c.sqlite3_column_blob(stmt, index);
            const len: usize = @intCast(c.sqlite3_column_bytes(stmt, index));
            const bytes: []const u8 = if (len == 0) "" else @as([*]const u8, @ptrCast(ptr orelse return error.OutOfMemory))[0..len];
            break :blk .{ .tag = .Blob, .payload = .{ .blob = h.Bytes.fromSlice(bytes, &h.host) } };
        },
        else => unreachable,
    };
}
fn textColumn(stmt: *c.sqlite3_stmt, index: i32) !h.Str {
    const ptr = c.sqlite3_column_text(stmt, index) orelse return error.OutOfMemory;
    const s = ptr[0..@intCast(c.sqlite3_column_bytes(stmt, index))];
    if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
    return h.str(s);
}
export fn roc_sqlite_finalize(id: u64) StatementUnit {
    const stmt = statements.get(id) orelse
        return invalid(StatementUnit, .InvalidStatement);
    _ = statements.remove(id);
    return unit(StatementUnit, c.sqlite3_finalize(stmt.ptr));
}
