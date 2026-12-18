const std = @import("std");
const hegel = @import("hegel.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const process = std.process;
const posix = std.posix;
const Bytes = []const u8;

pub fn main(init: process.Init) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 2) return error.ExpectedScenario;
    var scenario: Bytes = args[1];
    if (std.mem.eql(u8, scenario, "published")) return hegel.check(init.io, "0123", run);
    if (std.mem.eql(u8, scenario, "all")) {
        if (try hegel.check(init.io, "0123x", run) != 0) return 1;
        // Never let sampling skip the acknowledgement-before-commit window.
        scenario = "x";
    }
    if (scenario.len == 0 or scenario.len > 8 or std.mem.indexOfNone(u8, scenario, "0123x") != null)
        return error.InvalidScenario;
    if (try run(init.io, a, scenario)) |violation| {
        std.debug.print("{s}\n", .{violation});
        return 1;
    }
    std.debug.print("Passed: {s}\n", .{scenario});
    return 0;
}

fn run(io: Io, a: Allocator, scenario: Bytes) !?Bytes {
    var random: [16]u8 = undefined;
    try io.randomSecure(&random);
    const dir = try std.fmt.allocPrint(a, "/tmp/birdcage-{s}", .{std.fmt.bytesToHex(random, .lower)});
    try Io.Dir.createDirAbsolute(io, dir, .fromMode(0o700));
    defer Io.Dir.cwd().deleteTree(io, dir) catch |err| std.log.err("cleanup {s}: {t}", .{ dir, err });

    var ledger: Bytes = "";
    // Check a normal restart first: rebuilding could repair a broken projection.
    const boots = try std.mem.concat(a, u8, &.{ scenario, "0r" });
    for (boots, 0..) |step, i| {
        switch (try boot(io, a, dir, ledger, step)) {
            .ledger => |next| ledger = next,
            .violation => |why| {
                const phase = if (step == 'r') " after rebuild" else "";
                return try std.fmt.allocPrint(a, "boot {d}{s}: {s}\nReplay: just durability {s}", .{ i + 1, phase, why, scenario });
            },
        }
    }
    return null;
}

const Result = union(enum) { ledger: Bytes, violation: Bytes };

fn boot(io: Io, a: Allocator, dir: Bytes, ledger: Bytes, step: u8) !Result {
    var env = process.Environ.Map.init(a);
    try env.put("XDG_STATE_HOME", dir);
    if (step == 'r') {
        const result = try process.run(a, io, .{
            .argv = &.{ "build/birdcage-server", "rebuild" },
            .environ_map = &env,
            .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(8) } },
        });
        if (result.term != .exited or result.term.exited != 0)
            return .{ .violation = try std.fmt.allocPrint(a, "rebuild failed ({any}): {s}", .{ result.term, result.stderr }) };
    }
    const local = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    // Never answer CONNECT. A connection here means the router resumed its model request.
    var proxy = try local.listen(io, .{});
    defer proxy.deinit(io);
    var port = try local.listen(io, .{});
    const address = try std.fmt.allocPrint(a, "{f}", .{port.socket.address});
    port.deinit(io);

    try env.put("BIRDCAGE_LISTEN", address);
    try env.put("BIRDCAGE_API_TOKEN", "fixture");
    try env.put("OPENAI_API_KEY", "fixture");
    try env.put("HTTPS_PROXY", try std.fmt.allocPrint(a, "http://{f}", .{proxy.socket.address}));
    var server = try process.spawn(io, .{ .argv = &.{"build/birdcage-server"}, .environ_map = &env, .stderr = .pipe });
    defer server.kill(io);
    const banner = try line(io, a, server.stderr.?);
    if (!std.mem.startsWith(u8, banner, "Listening on ")) {
        std.log.err("{s}", .{banner});
        return error.StartupFailed;
    }

    var client = try process.spawn(io, .{
        .argv = &.{ "build/durability-client", address, dir, ledger, if (step == 'r') "0" else &.{step} },
        .environ_map = &env,
        .stdout = .pipe,
    });
    defer client.kill(io);
    const report = try line(io, a, client.stdout.?);
    if (std.mem.startsWith(u8, report, "Violation: ")) return .{ .violation = report };
    const cut, const next = std.mem.cutScalar(u8, report, ' ') orelse return error.BadClientReport;
    if (std.mem.eql(u8, cut, "model")) {
        if (!try readable(proxy.socket.handle, 2000)) return .{ .violation = "no model request for unfinished work" };
    } else if (!std.mem.eql(u8, cut, "now")) return error.BadClientReport;

    try posix.kill(server.id.?, .KILL);
    const term = try server.wait(io);
    if (term != .signal or term.signal != .KILL) return error.UnexpectedExit;
    return .{ .ledger = next };
}

fn readable(fd: posix.fd_t, timeout: i32) !bool {
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    return try posix.poll(&fds, timeout) > 0 and fds[0].revents & posix.POLL.IN != 0;
}

fn line(io: Io, a: Allocator, file: Io.File) !Bytes {
    if (!try readable(file.handle, 8000)) return error.ChildTimedOut;
    var reader = file.readerStreaming(io, try a.alloc(u8, 8192));
    return try reader.interface.takeDelimiter('\n') orelse error.ChildExited;
}
