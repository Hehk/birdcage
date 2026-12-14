const std = @import("std");
const h = @import("common.zig");
const abi = h.abi;
const c = @import("native");
const Unit = abi.SqliteCloseResult;
const Id = abi.SqliteOpenResult;
const StatementUnit = abi.SqliteBind_textResult;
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
export fn roc_sqlite_open(path: h.Str) Id {
    defer path.decref(&h.host);
    const s = h.cstr(path.asSlice()) catch return status(Id, c.SQLITE_MISUSE);
    defer h.A.free(s);
    var db: ?*c.sqlite3 = null;
    const rc = c.sqlite3_open(s.ptr, &db);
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
export fn roc_sqlite_bind_text(id: u64, index: i32, text: h.Str) StatementUnit {
    defer text.decref(&h.host);
    const stmt = statements.get(id) orelse
        return invalid(StatementUnit, .InvalidStatement);
    const s = text.asSlice();
    return unit(StatementUnit, c.sqlite3_bind_text64(
        stmt.ptr,
        index,
        s.ptr,
        s.len,
        @ptrFromInt(std.math.maxInt(usize)),
        c.SQLITE_UTF8,
    ));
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
export fn roc_sqlite_column_text(
    id: u64,
    index: i32,
) abi.SqliteColumn_textResult {
    const T = abi.SqliteColumn_textResult;
    const stmt = statements.get(id) orelse return invalid(T, .InvalidStatement);
    if (!stmt.row) return status(T, c.SQLITE_MISUSE);
    if (index < 0 or index >= c.sqlite3_column_count(stmt.ptr)) {
        return status(T, c.SQLITE_RANGE);
    }
    if (c.sqlite3_column_type(stmt.ptr, index) == c.SQLITE_NULL) {
        return status(T, c.SQLITE_MISMATCH);
    }
    const ptr = c.sqlite3_column_text(stmt.ptr, index) orelse
        return status(T, c.SQLITE_NOMEM);
    const s = ptr[0..@intCast(c.sqlite3_column_bytes(stmt.ptr, index))];
    if (!std.unicode.utf8ValidateSlice(s)) return status(T, c.SQLITE_MISMATCH);
    return h.ok(T, h.str(s));
}
export fn roc_sqlite_finalize(id: u64) StatementUnit {
    const stmt = statements.get(id) orelse
        return invalid(StatementUnit, .InvalidStatement);
    _ = statements.remove(id);
    return unit(StatementUnit, c.sqlite3_finalize(stmt.ptr));
}
