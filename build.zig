const std = @import("std");

pub fn build(b: *std.Build) void {
    const pkg_config = envOr(b, "PKG_CONFIG", "pkg-config");
    requirePkg(b, pkg_config, "libcurl", "7.85");
    requirePkg(b, pkg_config, "sqlite3", "3.53.0");

    const native = b.addTranslateC(.{
        .root_source_file = b.path("platform/native.h"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    native.addCFlags(pkgFlags(b, pkg_config, "--cflags"));

    const abi = b.createModule(.{
        .root_source_file = b.path("build/roc_platform_abi.zig"),
    });
    const host = b.addObject(.{
        .name = "birdcage-host",
        .root_module = b.createModule(.{
            .root_source_file = b.path("platform/host.zig"),
            .target = b.graph.host,
            .link_libc = true,
            .pic = true,
            .imports = &.{
                .{ .name = "abi", .module = abi },
                .{ .name = "protocol", .module = b.createModule(.{ .root_source_file = b.path("codemode-platform/protocol.zig") }) },
                .{ .name = "native", .module = native.createModule() },
            },
        }),
    });
    host.bundle_compiler_rt = true;

    const link = b.addSystemCommand(&.{envOr(b, "CC", "cc")});
    link.addFileArg(host.getEmittedBin());
    const fixture = b.option(bool, "worker-test", "Link the offline worker fixture") orelse false;
    link.addFileArg(b.path(if (fixture) "build/libworker-test.a" else "build/libserver.a"));
    link.addArgs(pkgFlags(b, pkg_config, "--libs"));
    link.addArgs(&.{ "-no-pie", "-Wl,-z,noexecstack", "-lm", "-o" });
    const name = if (fixture) "worker-test" else "birdcage-server";
    const server = link.addOutputFileArg(name);
    const install = b.addInstallFileWithDir(server, .prefix, name);
    b.getInstallStep().dependOn(&install.step);
}

fn envOr(b: *std.Build, name: []const u8, fallback: []const u8) []const u8 {
    const value = b.graph.environ_map.get(name) orelse return fallback;
    return if (value.len == 0) fallback else value;
}

fn requirePkg(
    b: *std.Build,
    pkg_config: []const u8,
    name: []const u8,
    version: []const u8,
) void {
    const flag = b.fmt("--atleast-version={s}", .{version});
    switch (b.runFallible(&.{ pkg_config, flag, name }, .{})) {
        .success => {},
        else => std.process.fatal(
            "pkg-config must find {s} {s} or newer",
            .{ name, version },
        ),
    }
}

fn pkgFlags(
    b: *std.Build,
    pkg_config: []const u8,
    flag: []const u8,
) []const []const u8 {
    const output = b.run(&.{ pkg_config, flag, "sqlite3", "libcurl" });
    var flags: std.ArrayList([]const u8) = .empty;
    var tokens = std.mem.tokenizeAny(u8, output, " \t\r\n");
    while (tokens.next()) |token| {
        flags.append(b.allocator, token) catch @panic("OOM");
    }
    return flags.items;
}
