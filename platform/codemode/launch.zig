//! Apply limits in a disposable process, never in the server's process.
const std = @import("std");
const linux = std.os.linux;
extern "c" fn alarm(c_uint) c_uint;

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 4) return error.InvalidArguments;
    const compile = std.mem.eql(u8, args[1], "compile");
    if (!compile and !std.mem.eql(u8, args[1], "guest")) return error.InvalidArguments;
    const parent = try std.fmt.parseInt(i32, args[2], 10);
    if (linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0) != 0 or linux.getppid() != parent) return error.ParentGone;
    try limit(.CPU, if (compile) 25 else 4);
    try limit(.AS, if (compile) 1 << 30 else 128 << 20);
    try limit(.FSIZE, 32 << 20);
    try limit(.CORE, 0);
    // The guest's wall budget includes time waiting for 30s Bash calls.
    _ = alarm(if (compile) 35 else 120);

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ try executable(init, "bwrap"), "--unshare-all", "--unshare-user", "--die-with-parent", "--new-session", "--disable-userns", "--cap-drop", "ALL", "--clearenv" });
    if (compile) {
        try argv.appendSlice(a, &.{ "--size", "134217728", "--tmpfs", "/tmp", "--proc", "/proc", "--dev", "/dev", "--setenv", "HOME", "/tmp", "--chdir", "/tmp" });
        for ([_][2][]const u8{
            .{ ".tools/roc/roc", "/roc" },                                     .{ try executable(init, "zig"), "/zig" },
            .{ "build/codemode/compile", "/compile" },                         .{ "build/codemode/host.o", "/host.o" },
            .{ args[3], "/app.roc" },                                          .{ "codemode-platform/main.roc", "/platform/main.roc" },
            .{ "codemode-platform/Workspace.roc", "/platform/Workspace.roc" }, .{ "codemode-platform/Request.roc", "/platform/Request.roc" },
        }) |pair| try argv.appendSlice(a, &.{ "--ro-bind", pair[0], pair[1] });
        try argv.appendSlice(a, &.{ "--remount-ro", "/", "/compile" });
    } else {
        try argv.appendSlice(a, &.{ "--as-pid-1", "--ro-bind", args[3], "/guest", "--seccomp", try std.fmt.allocPrint(a, "{d}", .{try filterFd()}), "/guest" });
    }
    const z = try a.allocSentinel(?[*:0]const u8, argv.items.len, null);
    for (argv.items, z) |arg, *p| p.* = (try a.dupeSentinel(u8, arg, 0)).ptr;
    _ = linux.execve(z[0].?, z.ptr, &.{null});
    return error.ExecFailed;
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

fn filterFd() !i32 {
    const fd = linux.memfd_create("guest-filter", 0);
    if (linux.errno(fd) != .SUCCESS) return error.FilterUnavailable;
    const Bpf = extern struct { code: u16, jt: u8 = 0, jf: u8 = 0, k: u32 };
    const kill: Bpf = .{ .code = 6, .k = 0x80000000 };
    const allow: Bpf = .{ .code = 6, .k = 0x7fff0000 };
    const program = comptime blk: {
        var p: [17]Bpf = undefined;
        @memset(&p, kill);
        p[0] = .{ .code = 0x20, .k = 4 }; // seccomp_data.arch
        p[1] = .{ .code = 0x15, .jt = 1, .k = 0xc000003e }; // x86-64 only
        p[3] = .{ .code = 0x20, .k = 0 }; // seccomp_data.nr
        for ([_]linux.SYS{ .read, .write, .rt_sigreturn, .execve, .exit, .exit_group }, 0..) |nr, i| {
            p[4 + 2 * i] = .{ .code = 0x15, .jf = 1, .k = @backingInt(nr) };
            p[5 + 2 * i] = allow;
        }
        break :blk p;
    };
    const data = std.mem.asBytes(&program);
    if (linux.write(@intCast(fd), data.ptr, data.len) != data.len or linux.lseek(@intCast(fd), 0, 0) != 0) return error.FilterUnavailable;
    return @intCast(fd);
}
