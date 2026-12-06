const std = @import("std");
const h = @import("../common.zig");
const sandbox = @import("sandbox.zig");
const abi = h.abi;
const cwd = std.Io.Dir.cwd();
const max_log = 8 << 20;
const max_guest = 32 << 20;
const Run = struct {
    lock: std.Io.File,
    log: std.Io.File,
    end: usize,
    guest: []u8,
    fingerprint: ?[64]u8 = null,
    child: ?std.process.Child = null,
};
// Trusted Roc owns each handle until close!; children and locks never enter a journal.
var runs: std.AutoHashMapUnmanaged(u64, *Run) = .empty;
var next_id: u64 = 1;

fn hash(data: []const u8) [64]u8 {
    var bytes: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &bytes, .{});
    return std.fmt.bytesToHex(bytes, .lower);
}

fn artifactHash(path: []const u8) ![64]u8 {
    const file = try cwd.openFile(h.io, path, .{});
    defer file.close(h.io);
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    var offset: usize = 0;
    var chunk: [8192]u8 = undefined;
    while (true) {
        const n = try file.readPositionalAll(h.io, &chunk, offset);
        if (n > max_guest - offset) return error.ArtifactTooLarge;
        sha.update(chunk[0..n]);
        if (n < chunk.len) break;
        offset += n;
    }
    return std.fmt.bytesToHex(sha.finalResult(), .lower);
}

fn directory(parent: std.Io.Dir, name: []const u8) !std.Io.Dir {
    parent.createDir(h.io, name, .fromMode(0o700)) catch |e| if (e != error.PathAlreadyExists) return e;
    try sandbox.syncDir(parent);
    return parent.openDir(h.io, name, .{ .iterate = true, .follow_symlinks = false });
}

fn append(run: *Run, record: []const u8) !void {
    if (record.len == 0 or std.mem.indexOfScalar(u8, record, '\n') != null) return error.InvalidRecord;
    if (record.len + 1 > max_log - run.end) return error.JournalQuotaExceeded;
    try run.log.writePositionalAll(h.io, record, run.end);
    try run.log.writePositionalAll(h.io, "\n", run.end + record.len);
    try run.log.sync(h.io);
    run.end += record.len + 1;
}

fn header(a: std.mem.Allocator, run: *Run, dir: std.Io.Dir, root: []const u8, body: []const u8, digest: []const u8, saved: []const u8) ![]const u8 {
    const nl = std.mem.indexOfScalar(u8, saved, '\n');
    const rest = if (nl) |n| saved[n + 1 ..] else "";
    const Header = struct { v: u32, source: []const u8, artifact: ?[]const u8 = null, compile_error: ?[]const u8 = null };
    const entry: Header = if (nl) |n| (try std.json.parseFromSliceLeaky(Header, a, saved[0..n], .{})) else blk: {
        var entry: Header = .{ .v = 1, .source = digest };
        entry.compile_error = try sandbox.compile(a, dir, root, body);
        if (entry.compile_error == null) {
            entry.artifact = try a.dupe(u8, &try artifactHash(run.guest));
        }
        try append(run, try std.json.Stringify.valueAlloc(a, entry, .{ .emit_null_optional_fields = false }));
        break :blk entry;
    };
    if (entry.v != 1 or !std.mem.eql(u8, entry.source, digest)) return error.InvalidHeader;
    if (entry.compile_error) |detail| {
        if (entry.artifact != null or rest.len != 0 or detail.len > @import("guest_pipe").value_limit) return error.InvalidHeader;
        return std.json.Stringify.valueAlloc(a, .{ .finish = .{ .err = detail } }, .{});
    }
    const fingerprint = entry.artifact orelse return error.InvalidHeader;
    if (fingerprint.len != 64) return error.InvalidHeader;
    run.fingerprint = fingerprint[0..64].*;
    if (rest.len == 0) return "";
    if (rest.len == 1) return error.InvalidJournal;
    return rest[0 .. rest.len - 1]; // strip the framing newline, not empty records
}

fn open(workspace: []const u8, identity: []const u8, body: []const u8) !abi.RunnerOpenOk {
    if (body.len > 16384) return error.SourceTooLarge;
    var arena = std.heap.ArenaAllocator.init(h.A);
    defer arena.deinit();
    const a = arena.allocator();
    const parent = std.fs.path.dirname(workspace) orelse return error.InvalidWorkspace;
    const base = try cwd.openDir(h.io, parent, .{ .iterate = true });
    defer base.close(h.io);
    const all = try directory(base, "runs");
    defer all.close(h.io);
    const key = hash(identity);
    const dir = try directory(all, &key);
    defer dir.close(h.io);
    const root = try std.fs.path.join(a, &.{ parent, "runs", &key });
    const lock = try dir.createFile(h.io, "lock", .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true, .permissions = .fromMode(0o600) });
    errdefer lock.close(h.io);
    const digest = hash(body);
    const filename = try std.fmt.allocPrint(a, "{s}.jsonl", .{digest});
    var it = dir.iterate();
    while (try it.next(h.io)) |e| {
        if (std.mem.endsWith(u8, e.name, ".jsonl") and !std.mem.eql(u8, e.name, filename)) return error.SourceChanged;
    }
    const log = try dir.createFile(h.io, filename, .{ .truncate = false, .read = true, .permissions = .fromMode(0o600) });
    errdefer log.close(h.io);
    try sandbox.syncDir(dir);
    const data = try dir.readFileAlloc(h.io, filename, a, .limited(max_log));
    const end = if (std.mem.lastIndexOfScalar(u8, data, '\n')) |n| n + 1 else 0;
    if (end != data.len) try log.setLength(h.io, end);
    try log.sync(h.io);
    if (!std.unicode.utf8ValidateSlice(data[0..end])) return error.InvalidJournal;
    const run = try h.A.create(Run);
    errdefer h.A.destroy(run);
    run.* = .{ .lock = lock, .log = log, .end = end, .guest = try std.fs.path.join(h.A, &.{ root, "guest" }) };
    errdefer h.A.free(run.guest);
    const records = try header(a, run, dir, root, body, &digest, data[0..end]);
    const id = next_id;
    next_id += 1;
    try runs.put(h.A, id, run);
    return .{ .handle = id, .history = h.str(records) };
}

export fn roc_runner_open(workspace: h.Str, identity: h.Str, body: h.Str) abi.RunnerOpenResult {
    defer workspace.decref(&h.host);
    defer identity.decref(&h.host);
    defer body.decref(&h.host);
    return h.ok(abi.RunnerOpenResult, open(workspace.asSlice(), identity.asSlice(), body.asSlice()) catch |e| return h.fail(abi.RunnerOpenResult, h.str(@errorName(e))));
}

fn next(run: *Run) !abi.RunnerNextOk {
    if (run.child == null) {
        const fingerprint = run.fingerprint orelse return error.NoArtifact;
        if (!std.mem.eql(u8, &fingerprint, &try artifactHash(run.guest))) return error.ArtifactChanged;
        run.child = try sandbox.start(run.guest);
    }
    return sandbox.next(&run.child.?);
}

export fn roc_runner_next(id: u64) abi.RunnerNextResult {
    const T = abi.RunnerNextResult;
    const run = runs.get(id) orelse return h.fail(T, h.str("Invalid run"));
    return h.ok(T, next(run) catch |e| return h.fail(T, h.str(@errorName(e))));
}

export fn roc_runner_reply(id: u64, ok: bool, value: h.Str) abi.RunnerReplyResult {
    defer value.decref(&h.host);
    const T = abi.RunnerReplyResult;
    const run = runs.get(id) orelse return h.fail(T, h.str("Invalid run"));
    if (run.child == null) return h.fail(T, h.str("Guest not running"));
    sandbox.reply(&run.child.?, ok, value.asSlice()) catch |e| return h.fail(T, h.str(@errorName(e)));
    return h.ok(T, .{});
}

export fn roc_runner_append(id: u64, value: h.Str) abi.RunnerReplyResult {
    defer value.decref(&h.host);
    const T = abi.RunnerReplyResult;
    const run = runs.get(id) orelse return h.fail(T, h.str("Invalid run"));
    append(run, value.asSlice()) catch |e| return h.fail(T, h.str(@errorName(e)));
    return h.ok(T, .{});
}

export fn roc_runner_close(id: u64) void {
    const entry = runs.fetchRemove(id) orelse return;
    const run = entry.value;
    if (run.child) |*child| child.kill(h.io);
    run.log.close(h.io);
    run.lock.close(h.io);
    h.A.free(run.guest);
    h.A.destroy(run);
}
