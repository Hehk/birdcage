//! Replay synced outcomes by position. If the runner dies before sync, even a mutation may repeat.
const std = @import("std");
const workspace_ops = @import("workspace.zig");
const guest_pipe = @import("guest_pipe");
pub var io: std.Io = undefined;
const sandbox = @import("sandbox.zig");
const cwd = std.Io.Dir.cwd();
const max_log = 8 << 20;
const max_guest = 32 << 20;
const Run = struct {
    log: std.Io.File,
    end: usize,
    guest: []u8,
};
fn hash(data: []const u8) [64]u8 {
    var bytes: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &bytes, .{});
    return std.fmt.bytesToHex(bytes, .lower);
}

fn artifactHash(path: []const u8) ![64]u8 {
    const file = try cwd.openFile(io, path, .{});
    defer file.close(io);
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    var offset: usize = 0;
    var chunk: [8192]u8 = undefined;
    while (true) {
        const n = try file.readPositionalAll(io, &chunk, offset);
        if (n > max_guest - offset) return error.ArtifactTooLarge;
        sha.update(chunk[0..n]);
        if (n < chunk.len) break;
        offset += n;
    }
    return std.fmt.bytesToHex(sha.finalResult(), .lower);
}

fn directory(parent: std.Io.Dir, name: []const u8) !std.Io.Dir {
    parent.createDir(io, name, .fromMode(0o700)) catch |e| if (e != error.PathAlreadyExists) return e;
    try sandbox.syncDir(parent);
    return parent.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
}

fn append(run: *Run, record: []const u8) !void {
    if (record.len == 0 or std.mem.indexOfScalar(u8, record, '\n') != null) return error.InvalidRecord;
    if (record.len + 1 > max_log - run.end) return error.JournalQuotaExceeded;
    try run.log.writePositionalAll(io, record, run.end);
    try run.log.writePositionalAll(io, "\n", run.end + record.len);
    try run.log.sync(io);
    run.end += record.len + 1;
}

const Preparation = union(enum) {
    ready: struct { fingerprint: [64]u8, records: []const u8 },
    compile_error: []const u8,
};

fn header(a: std.mem.Allocator, run: *Run, dir: std.Io.Dir, root: []const u8, body: []const u8, digest: []const u8, saved: []const u8) !Preparation {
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
        if (entry.artifact != null or rest.len != 0 or detail.len > guest_pipe.value_limit or !std.unicode.utf8ValidateSlice(detail)) return error.InvalidHeader;
        return .{ .compile_error = detail };
    }
    const fingerprint = entry.artifact orelse return error.InvalidHeader;
    if (fingerprint.len != 64) return error.InvalidHeader;
    if (rest.len == 1) return error.InvalidJournal;
    return .{ .ready = .{ .fingerprint = fingerprint[0..64].*, .records = if (rest.len == 0) "" else rest[0 .. rest.len - 1] } };
}

fn runName(a: std.mem.Allocator, identity: []const u8, digest: []const u8) ![]const u8 {
    // An already-active v1 checkpoint still addresses its original journal.
    if (std.mem.startsWith(u8, identity, "{")) return a.dupe(u8, &hash(identity));
    const event = std.fmt.parseInt(u64, identity, 10) catch return error.InvalidEventId;
    const name = try std.fmt.allocPrint(a, "{d}__{s}", .{ event, digest });
    if (event == 0 or !std.mem.eql(u8, name[0 .. name.len - digest.len - 2], identity)) return error.InvalidEventId;
    return name;
}

fn asFile(dir: std.Io.Dir) std.Io.File {
    return .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
}

fn checkName(all: std.Io.Dir, identity: []const u8, name: []const u8) !void {
    if (identity[0] == '{') return;
    const prefix = name[0 .. identity.len + 2];
    var it = all.iterate();
    while (try it.next(io)) |e| {
        if (std.mem.startsWith(u8, e.name, prefix) and !std.mem.eql(u8, e.name, name)) return error.SourceChanged;
    }
}

fn openRun(all: std.Io.Dir, identity: []const u8, name: []const u8) !std.Io.Dir {
    try asFile(all).lock(io, .exclusive);
    defer asFile(all).unlock(io);
    try checkName(all, identity, name);
    return directory(all, name);
}

fn cleanup(a: std.mem.Allocator, workspace: []const u8, identity: []const u8, source: []const u8) !void {
    const name = try runName(a, identity, &hash(source));
    const parent = std.fs.path.dirname(workspace) orelse return error.InvalidWorkspace;
    const base = cwd.openDir(io, parent, .{ .follow_symlinks = false }) catch |e| if (e == error.FileNotFound) return else return e;
    defer base.close(io);
    const all = base.openDir(io, "runs", .{ .iterate = true, .follow_symlinks = false }) catch |e| if (e == error.FileNotFound) return else return e;
    defer all.close(io);
    try asFile(all).lock(io, .exclusive);
    defer asFile(all).unlock(io);
    try checkName(all, identity, name);
    try all.deleteTree(io, name);
    try sandbox.syncDir(all);
}

fn execute(a: std.mem.Allocator, workspace: []const u8, identity: []const u8, body: []const u8) ![]const u8 {
    if (body.len > 16384) return error.SourceTooLarge;
    const parent = std.fs.path.dirname(workspace) orelse return error.InvalidWorkspace;
    const base = try cwd.openDir(io, parent, .{ .iterate = true });
    defer base.close(io);
    const all = try directory(base, "runs");
    defer all.close(io);
    const digest = hash(body);
    const key = try runName(a, identity, &digest);
    const dir = try openRun(all, identity, key);
    defer dir.close(io);
    const root = try std.fs.path.join(a, &.{ parent, "runs", key });
    const lock = try dir.createFile(io, "lock", .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true, .permissions = .fromMode(0o600) });
    defer lock.close(io);
    const filename = try std.fmt.allocPrint(a, "{s}.jsonl", .{digest});
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (std.mem.endsWith(u8, e.name, ".jsonl") and !std.mem.eql(u8, e.name, filename)) return error.SourceChanged;
    }
    const log = try dir.createFile(io, filename, .{ .truncate = false, .read = true, .permissions = .fromMode(0o600) });
    defer log.close(io);
    try sandbox.syncDir(dir);
    const data = try dir.readFileAlloc(io, filename, a, .limited(max_log));
    const end = if (std.mem.lastIndexOfScalar(u8, data, '\n')) |n| n + 1 else 0;
    if (end != data.len) try log.setLength(io, end);
    try log.sync(io);
    if (!std.unicode.utf8ValidateSlice(data[0..end])) return error.InvalidJournal;
    var run: Run = .{ .log = log, .end = end, .guest = try std.fs.path.join(a, &.{ root, "guest" }) };
    const ready = switch (try header(a, &run, dir, root, body, &digest, data[0..end])) {
        .compile_error => |detail| return display(a, .{ .err = detail }),
        .ready => |artifact| artifact,
    };
    const records = ready.records;
    var history: std.ArrayList(Outcome) = .empty;
    if (records.len != 0) {
        var lines = std.mem.splitScalar(u8, records, '\n');
        while (lines.next()) |line| {
            const row = try std.json.parseFromSliceLeaky(Row, a, line, .{});
            switch (row) {
                .finish => |value| {
                    if (lines.next() != null) return error.InvalidJournal;
                    return display(a, try value.validate());
                },
                .tool_result => |value| {
                    if (history.items.len >= 128) return error.InvalidJournal;
                    try history.append(a, try value.validate());
                },
            }
        }
    }
    if (!std.mem.eql(u8, &ready.fingerprint, &try artifactHash(run.guest))) return error.ArtifactChanged;
    var child = try sandbox.start(run.guest);
    defer child.kill(io);
    var cursor: usize = 0;
    while (true) : (cursor += 1) {
        var step = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer step.deinit();
        const tmp = step.allocator();
        const frame = try sandbox.next(tmp, &child);
        switch (frame.kind) {
            .ok, .err => {
                if (cursor < history.items.len) return error.PrematureFinish;
                const value: Outcome = if (frame.kind == .ok) .{ .ok = frame.value } else .{ .err = frame.value };
                try appendRow(tmp, &run, .{ .finish = value });
                return a.dupe(u8, try display(tmp, value));
            },
            .call, .read => {
                if (cursor >= 128) return error.TooManyCalls;
                const value = if (cursor < history.items.len) history.items[cursor] else live: {
                    const result = workspace_ops.dispatch(tmp, io, workspace, frame.kind, frame.value);
                    const live_result: Outcome = if (result) |v| .{ .ok = try bounded(tmp, v, guest_pipe.value_limit) } else |e| .{ .err = workspace_ops.message(e) };
                    try appendRow(tmp, &run, .{ .tool_result = live_result });
                    break :live live_result;
                };
                try sandbox.reply(&child, value == .ok, value.text());
            },
        }
    }
}

const Outcome = union(enum) {
    ok: []const u8,
    err: []const u8,

    fn text(value: Outcome) []const u8 {
        return switch (value) {
            inline else => |s| s,
        };
    }

    fn validate(value: Outcome) !Outcome {
        if (value.text().len > guest_pipe.value_limit or !std.unicode.utf8ValidateSlice(value.text())) return error.InvalidOutcome;
        return value;
    }
};
const Row = union(enum) { tool_result: Outcome, finish: Outcome };

fn appendRow(a: std.mem.Allocator, run: *Run, row: Row) !void {
    try append(run, try std.json.Stringify.valueAlloc(a, row, .{ .emit_null_optional_fields = false }));
}

fn bounded(a: std.mem.Allocator, value: []const u8, limit: usize) ![]const u8 {
    if (value.len <= limit) return value;
    const marker = "\n[truncated]";
    var n = limit - marker.len;
    while (value[n] & 0xc0 == 0x80) n -= 1;
    return std.mem.concat(a, u8, &.{ value[0..n], marker });
}

fn display(a: std.mem.Allocator, value: Outcome) ![]const u8 {
    const body = try bounded(a, value.text(), 48000);
    return if (value == .ok) body else std.mem.concat(a, u8, &.{ "Error: ", body });
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    io = init.io;
    const args = try init.minimal.args.toSlice(a);
    const cleaning = args.len == 5 and std.mem.eql(u8, args[4], "cleanup");
    if (args.len != 4 and !cleaning) return error.InvalidArguments;
    const parent = try std.fmt.parseInt(i32, args[1], 10);
    const linux = std.os.linux;
    if (linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0) != 0 or linux.getppid() != parent) return error.ParentGone;
    var buf: [4096]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(io, &buf);
    const source = try reader.interface.allocRemaining(a, .limited(16384));
    const operation: anyerror![]const u8 = if (cleaning) blk: {
        cleanup(a, args[2], args[3], source) catch |e| break :blk e;
        break :blk "";
    } else execute(a, args[2], args[3], source);
    const output = operation catch |e| {
        try std.Io.File.stdout().writeStreamingAll(io, @errorName(e));
        std.process.exit(1);
    };
    try std.Io.File.stdout().writeStreamingAll(io, output);
}
