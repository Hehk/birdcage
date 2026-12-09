//! Apply limits in a disposable process, never in the server's process.
const std = @import("std");
const linux = std.os.linux;
extern "c" fn alarm(c_uint) c_uint;

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const Mode = enum { compile_wasm, bash };
    if (args.len < 2) return error.InvalidArguments;
    const mode = std.meta.stringToEnum(Mode, args[1]) orelse return error.InvalidArguments;
    if (args.len != 5) return error.InvalidArguments;
    const parent = try std.fmt.parseInt(i32, args[2], 10);
    if (linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0) != 0 or linux.getppid() != parent) return error.ParentGone;
    try limit(.CORE, 0);
    var argv: std.ArrayList([]const u8) = .empty;
    switch (mode) {
        .compile_wasm => {
            try limit(.CPU, 25);
            try limit(.AS, 1 << 30);
            try limit(.FSIZE, 32 << 20);
            _ = alarm(35);
        },
        .bash => {
            try limit(.AS, 256 << 20);
            try limit(.FSIZE, 64 << 20);
            if (linux.prctl(@backingInt(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0) != 0) return error.NoNewPrivilegesFailed;
            try argv.appendSlice(a, &.{ try executable(init, "timeout"), "--foreground", "--signal=KILL", "30s" });
        },
    }
    try argv.appendSlice(a, &.{ try executable(init, "bwrap"), "--unshare-all", "--unshare-user", "--die-with-parent", "--new-session", "--disable-userns", "--cap-drop", "ALL", "--clearenv" });
    switch (mode) {
        .compile_wasm => {
            try argv.appendSlice(a, &.{ "--size", "134217728", "--tmpfs", "/tmp", "--proc", "/proc", "--dev", "/dev", "--setenv", "HOME", "/tmp", "--chdir", "/tmp" });
            for ([_][2][]const u8{
                .{ ".tools/roc/roc", "/roc" },                                .{ try executable(init, "zig"), "/zig" },
                .{ args[3], "/compile" },                                     .{ args[4], "/host.o" },
                .{ "codemode-platform/wasm/main.roc", "/platform/main.roc" }, .{ "codemode-platform/wasm/Tools.roc", "/platform/Tools.roc" },
            }) |pair| try argv.appendSlice(a, &.{ "--ro-bind", pair[0], pair[1] });
            try argv.appendSlice(a, &.{ "--remount-ro", "/", "/compile" });
        },
        .bash => try bashArgs(init, &argv, args[3], args[4]),
    }
    const z = try a.allocSentinel(?[*:0]const u8, argv.items.len, null);
    for (argv.items, z) |arg, *p| p.* = (try a.dupeSentinel(u8, arg, 0)).ptr;
    _ = linux.execve(z[0].?, z.ptr, &.{null});
    return error.ExecFailed;
}

fn bashArgs(init: std.process.Init, argv: *std.ArrayList([]const u8), workspace: []const u8, command: []const u8) !void {
    const a = init.arena.allocator();
    const toolbox = @import("bash_config").toolbox;
    const paths = try std.Io.Dir.cwd().readFileAlloc(init.io, toolbox ++ "/store-paths", a, .limited(1 << 20));
    var lines = std.mem.tokenizeScalar(u8, paths, '\n');
    while (lines.next()) |path| try argv.appendSlice(a, &.{ "--ro-bind", path, path });
    try argv.appendSlice(a, &.{
        "--ro-bind",  toolbox ++ "/bin", "/bin",     "--symlink", "/bin",                                                         "/usr/bin",
        "--dev",      "/dev",            "--proc",   "/proc",     "--remount-ro",                                                 "/proc",
        "--size",     "67108864",        "--tmpfs",  "/tmp",      "--bind",                                                       workspace,
        "/workspace", "--remount-ro",    "/",        "--chdir",   "/workspace",                                                   "--setenv",
        "PATH",       "/bin",            "--setenv", "HOME",      "/tmp",                                                         "--",
        "/bin/bash",  "--noprofile",     "--norc",   "-c",
        // Apply the process limit inside the user namespace, before executing user code.
               "ulimit -u 128 && exec /bin/bash --noprofile --norc -c \"$1\"", "bash",
        command,
    });
}

fn limit(kind: std.posix.rlimit_resource, value: u64) !void {
    try std.posix.setrlimit(kind, .{ .cur = value, .max = value });
}

fn executable(init: std.process.Init, name: []const u8) ![]const u8 {
    const a = init.arena.allocator();
    var dirs = std.mem.tokenizeScalar(u8, init.environ_map.get("PATH") orelse return error.NoPath, ':');
    while (dirs.next()) |dir| {
        if (!std.fs.path.isAbsolute(dir)) continue;
        const candidate = try std.fs.path.join(a, &.{ dir, name });
        std.Io.Dir.cwd().access(init.io, candidate, .{ .execute = true }) catch continue;
        return candidate;
    }
    return error.ToolNotFound;
}
