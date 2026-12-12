const std = @import("std");
const h = @import("common.zig");
const Options = h.abi.ProcessRunArg1;
const Result = h.abi.ProcessRunResult;

export fn roc_process_monotonic_ms() u64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(h.io).nanoseconds, std.time.ns_per_ms));
}

export fn roc_process_run(args: h.Strings, options: Options) Result {
    defer h.abi.decrefListOfStr(args, &h.host);
    defer options.decref(&h.host);
    var arena = std.heap.ArenaAllocator.init(h.A);
    defer arena.deinit();
    return run(arena.allocator(), args.items(), options) catch |err|
        h.fail(Result, switch (err) {
            error.InvalidArguments, error.EmbeddedNul, error.InvalidEnvName => .{ .tag = .InvalidArguments, .payload = .{ .invalid_arguments = h.str(@errorName(err)) } },
            else => .{ .tag = .SpawnFailed, .payload = .{ .spawn_failed = h.str(@errorName(err)) } },
        });
}

// Short Roc strings live inside the record, so borrow the original rather than a copy.
fn checked(text: *const h.Str) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text.asSlice(), 0) != null) return error.EmbeddedNul;
    return text.asSlice();
}

fn run(a: std.mem.Allocator, args: []const h.Str, options: Options) !Result {
    const io = h.io;
    const ms = options.timeout_ms;
    if (args.len == 0 or ms == 0) return error.InvalidArguments;
    const dir = try std.Io.Dir.cwd().openDir(io, try checked(&options.directory), .{ .follow_symlinks = false });
    defer dir.close(io);
    var env = std.process.Environ.Map.init(a);
    for (options.env.items()) |*entry| {
        const name = try checked(&entry.name);
        if (!std.process.Environ.Map.validateKeyForPut(name)) return error.InvalidEnvName;
        try env.put(name, try checked(&entry.value));
    }
    const prefix = [_][]const u8{
        "timeout",
        "--kill-after=2s",
        try std.fmt.allocPrint(a, "{d}.{d:0>3}s", .{ ms / 1000, ms % 1000 }),
        "prlimit",
        "--core=0",
        try std.fmt.allocPrint(a, "--cpu={d}", .{options.cpu_seconds}),
        try std.fmt.allocPrint(a, "--as={d}", .{options.memory_bytes}),
        try std.fmt.allocPrint(a, "--fsize={d}", .{options.file_bytes}),
        "--",
    };
    const argv = try a.alloc([]const u8, prefix.len + args.len);
    @memcpy(argv[0..prefix.len], &prefix);
    for (args, argv[prefix.len..]) |*arg, *dest| dest.* = try checked(arg);

    // RLIMIT_FSIZE bounds the backing file. Pipes can block on a descendant that inherited them.
    const linux = std.os.linux;
    const fd = linux.memfd_create("process-output", linux.MFD.CLOEXEC);
    if (linux.errno(fd) != .SUCCESS) return outputFailed(@tagName(linux.errno(fd)));
    const output: std.Io.File = .{ .handle = @intCast(fd), .flags = .{ .nonblocking = false } };
    defer output.close(io);
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .dir = dir },
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .{ .file = output },
        .stderr = .{ .file = output },
    });
    defer child.kill(io);
    const term = child.wait(io) catch |e| return h.fail(Result, .{ .tag = .WaitFailed, .payload = .{ .wait_failed = h.str(@errorName(e)) } });
    const status = switch (term) {
        .exited => |code| code,
        else => return h.fail(Result, .{ .tag = .ChildSignaled, .payload = undefined }),
    };
    const bytes = readOutput(a, output, options.output_bytes) catch |e| return outputFailed(@errorName(e));
    if (status == 1 and std.mem.startsWith(u8, bytes, "prlimit:")) {
        return h.fail(Result, .{ .tag = .ResourceLimitFailed, .payload = undefined });
    }
    return h.ok(Result, h.abi.ProcessRunOk{ .status = status, .output = h.Bytes.fromSlice(bytes, &h.host) });
}

fn readOutput(a: std.mem.Allocator, output: std.Io.File, limit: u64) ![]const u8 {
    const buffer = try a.alloc(u8, @min(limit, (try output.stat(h.io)).size));
    return buffer[0..try output.readPositionalAll(h.io, buffer, 0)];
}

fn outputFailed(detail: []const u8) Result {
    return h.fail(Result, .{ .tag = .OutputFailed, .payload = .{ .output_failed = h.str(detail) } });
}
