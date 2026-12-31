const std = @import("std");
const c = @import("wasmtime");
const rt = @import("runtime");
const alloc = std.heap.c_allocator;
const has_interpreter = @hasDecl(rt, "InterpreterCache");
const Cache = if (has_interpreter) rt.InterpreterCache else void;
const native_fuel: u64 = 1_000_000;

const requests = [_][]const u8{
    "{\"v\":1,\"tool\":\"read\",\"path\":\"package.json\"}",
    "{\"v\":1,\"tool\":\"read\",\"path\":\"notes.txt\"}",
};
const replies = [_][]const u8{ "\x01 {\"name\":\"birdcage-demo\"}\n", "\x00No such file or directory" };
const Fixture = enum {
    pure,
    effect,
    scan,

    fn expected(self: Fixture) []const u8 {
        return switch (self) {
            .pure => "src/core/Repl.roc\nsrc/core/Storage.roc",
            .effect => "Manifest: {\"name\":\"birdcage-demo\"}; notes: no notes",
            .scan => "128 source files; 2368 path bytes",
        };
    }
};

const Stamp = struct {
    wall: i64 = 0,
    cpu: i64 = 0,

    fn now() Stamp {
        return .{ .wall = clock(c.CLOCK_MONOTONIC), .cpu = clock(c.CLOCK_PROCESS_CPUTIME_ID) };
    }

    fn since(start: Stamp) Stamp {
        const end = now();
        return .{ .wall = end.wall - start.wall, .cpu = end.cpu - start.cpu };
    }

    fn add(self: *Stamp, elapsed: Stamp) void {
        self.wall += elapsed.wall;
        self.cpu += elapsed.cpu;
    }
};

fn clock(id: c.clockid_t) i64 {
    var ts: c.timespec = undefined;
    if (c.clock_gettime(id, &ts) != 0) unreachable;
    return ts.tv_sec * std.time.ns_per_s + ts.tv_nsec;
}

fn peakRss() i64 {
    const linux = std.os.linux;
    var ru: linux.rusage = undefined;
    if (linux.getrusage(0, &ru) != 0) unreachable;
    return ru.maxrss;
}

fn memory(call: *rt.Invocation) usize {
    return c.wasmtime_memory_data_size(c.wasmtime_store_context(call.store), &call.memory);
}

fn usedFuel(call: *rt.Invocation, interpreted: bool) !u64 {
    if (has_interpreter) return (if (interpreted) rt.interpreter_fuel else native_fuel) - try call.remainingFuel();
    var remaining: u64 = undefined;
    if (c.wasmtime_context_get_fuel(c.wasmtime_store_context(call.store), &remaining) != null) return error.FuelUnavailable;
    return native_fuel - remaining;
}

fn liveRss(io: std.Io) !u64 {
    const file = try std.Io.Dir.cwd().openFile(io, "/proc/self/smaps_rollup", .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    while (try reader.interface.takeDelimiter('\n')) |line| {
        if (!std.mem.startsWith(u8, line, "Rss:")) continue;
        var fields = std.mem.tokenizeAny(u8, line[4..], " \t");
        return std.fmt.parseInt(u64, fields.next() orelse return error.MissingRss, 10);
    }
    return error.MissingRss;
}

const Sample = struct {
    runtime: Stamp = .{},
    load: Stamp = .{},
    prepare: Stamp = .{},
    start: Stamp = .{},
    guest: Stamp = .{},
    journal: Stamp = .{},
    teardown: Stamp = .{},
    observe: Stamp = .{},
    fuel: u64 = 0,
    program_bytes: usize = 0,
    journal_bytes: usize = 0,
    linear_bytes: usize = 0,
    peak_kib: i64 = 0,
    live_kib: ?u64 = null,
    requests: usize = 0,
    stub_calls: usize = 0,
};

fn sample(io: std.Io, cache: *Cache, wasm: []const u8, dir: std.Io.Dir, fixture: Fixture, replay: bool, probe: bool) !Sample {
    var s: Sample = .{};
    const total = Stamp.now();
    const interpreting = wasm.len != 0;
    const load = Stamp.now();
    const name = if (!interpreting) "guest.wasm" else if (replay) "recipe" else "body";
    const input = try dir.readFileAlloc(io, name, alloc, .limited(1024 * 1024));
    defer alloc.free(input);
    s.load = load.since();
    var start = Stamp.now();
    const call = blk: {
        if (has_interpreter) if (interpreting) {
            var buffer: [rt.max_recipe_bytes]u8 = undefined;
            const recipe = if (replay) input else fresh: {
                const recipe = try cache.prepare(io, .cwd(), wasm, &buffer, .worker, input);
                try dir.writeFile(io, .{ .sub_path = "recipe", .data = recipe });
                s.prepare = start.since();
                start = Stamp.now();
                break :fresh recipe;
            };
            s.program_bytes = recipe.len;
            break :blk try cache.start(io, .cwd(), wasm, recipe, .worker);
        };
        if (interpreting) return error.NoInterpreter;
        s.program_bytes = input.len;
        break :blk try rt.Invocation.start(input, "birdcage_v1", "call_tool", native_fuel);
    };
    s.start = start.since();
    errdefer call.deinit();
    var stamp = Stamp.now();
    var step = try call.poll();
    s.guest = stamp.since();
    while (step == .next) {
        stamp = Stamp.now();
        const index = s.requests;
        if (fixture != .effect or index >= requests.len or !std.mem.eql(u8, step.next, requests[index])) return error.UnexpectedRequest;
        const row = ([_][]const u8{ "reply0", "reply1" })[index];
        const reply = if (replay) try dir.readFileAlloc(io, row, alloc, .limited(16385)) else replies[index];
        defer if (replay) alloc.free(reply);
        if (reply.len == 0 or reply[0] > 1) return error.InvalidReply;
        if (!replay) {
            try dir.writeFile(io, .{ .sub_path = row, .data = reply });
            s.stub_calls += 1;
        }
        s.journal_bytes += reply.len;
        s.requests += 1;
        s.journal.add(stamp.since());
        stamp = Stamp.now();
        step = try call.resumeWith(reply[1..], reply[0] == 1);
        s.guest.add(stamp.since());
    }
    if (s.requests != (if (fixture == .effect) @as(usize, requests.len) else 0)) return error.UnexpectedRequestCount;
    if (!step.done.ok or !std.mem.eql(u8, step.done.bytes, fixture.expected())) {
        std.debug.print("{s}: ok={} result={s}\n", .{ @tagName(fixture), step.done.ok, step.done.bytes });
        return error.UnexpectedResult;
    }
    if (replay) {
        const next = ([_][]const u8{ "reply0", "reply1", "reply2" })[s.requests];
        if (dir.access(io, next, .{})) |_| return error.UnconsumedReply else |err| if (err != error.FileNotFound) return err;
    }
    s.fuel = try usedFuel(call, interpreting);
    s.linear_bytes = memory(call);
    if (probe) {
        stamp = Stamp.now();
        s.live_kib = try liveRss(io);
        s.observe = stamp.since();
    }
    stamp = Stamp.now();
    call.deinit();
    s.teardown = stamp.since();
    s.runtime = total.since();
    s.runtime.wall -= s.observe.wall;
    s.runtime.cpu -= s.observe.cpu;
    s.peak_kib = peakRss();
    return s;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const wasm = if (args.len == 2) args[1] else "";
    var cache: Cache = if (has_interpreter) .{} else {};
    defer if (has_interpreter) cache.deinit();
    var read_buffer: [4096]u8 = undefined;
    var in = std.Io.File.stdin().reader(io, &read_buffer);
    var out_buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writer(io, &out_buffer);
    const w = &out.interface;
    while (try in.interface.takeDelimiter('\n')) |command| {
        if (std.mem.eql(u8, command, "boot")) {
            if (!has_interpreter) return error.NoInterpreter;
            const rss_before = try liveRss(io);
            var buffer: [rt.max_recipe_bytes]u8 = undefined;
            const start = Stamp.now();
            _ = try cache.prepare(io, .cwd(), wasm, &buffer, .worker, "Ok(\"\")");
            try std.json.Stringify.value(.{ .prep = start.since(), .peak_kib = peakRss(), .rss_before_kib = rss_before, .rss_after_kib = try liveRss(io) }, .{}, w);
        } else {
            var parts = std.mem.splitScalar(u8, command, ' ');
            const fixture = std.meta.stringToEnum(Fixture, parts.next() orelse return error.BadCommand) orelse return error.BadCommand;
            const mode = parts.next() orelse return error.BadCommand;
            const path = parts.rest();
            var dir = try std.Io.Dir.cwd().openDir(io, path, .{});
            defer dir.close(io);
            const probe = std.mem.startsWith(u8, mode, "probe-");
            const replay = std.mem.endsWith(u8, mode, "replay");
            try std.json.Stringify.value(try sample(io, &cache, wasm, dir, fixture, replay, probe), .{}, w);
        }
        try w.writeByte('\n');
        try w.flush();
    }
}
