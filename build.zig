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
    addCodemodeArtifacts(b);
    const runner = b.addExecutable(.{
        .name = "runner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("platform/codemode/runner.zig"),
            .target = b.graph.host,
            .optimize = .small,
            .link_libc = true,
            .imports = &.{
                .{ .name = "guest_pipe", .module = b.createModule(.{ .root_source_file = b.path("codemode-platform/guest_pipe.zig") }) },
                .{ .name = "native", .module = native.createModule() },
            },
        }),
    });
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(runner.getEmittedBin(), .prefix, "codemode/runner").step);
    const host = b.addObject(.{
        .name = "birdcage-host",
        .root_module = b.createModule(.{
            .root_source_file = b.path("platform/host.zig"),
            .target = b.graph.host,
            .link_libc = true,
            .pic = true,
            .imports = &.{
                .{ .name = "abi", .module = abi },
                .{ .name = "native", .module = native.createModule() },
            },
        }),
    });
    host.bundle_compiler_rt = true;

    const link = b.addSystemCommand(&.{envOr(b, "CC", "cc")});
    link.addFileArg(host.getEmittedBin());
    link.addFileArg(b.path("build/libserver.a"));
    link.addArgs(pkgFlags(b, pkg_config, "--libs"));
    link.addArgs(&.{ "-no-pie", "-Wl,-z,noexecstack", "-lm", "-o" });
    const name = "birdcage-server";
    const server = link.addOutputFileArg(name);
    const install = b.addInstallFileWithDir(server, .prefix, name);
    b.getInstallStep().dependOn(&install.step);
}

fn addCodemodeArtifacts(b: *std.Build) void {
    const target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl });
    const host = b.addObject(.{
        .name = "codemode-host",
        .root_module = b.createModule(.{
            .root_source_file = b.path("codemode-platform/host.zig"),
            .target = target,
            .optimize = .small,
            .single_threaded = true,
            .imports = &.{.{ .name = "abi", .module = b.createModule(.{
                .root_source_file = b.path("build/codemode/roc_platform_abi.zig"),
            }) }},
        }),
    });
    host.bundle_compiler_rt = true;
    const install = b.addInstallFileWithDir(host.getEmittedBin(), .prefix, "codemode/host.o");
    b.getInstallStep().dependOn(&install.step);

    const Tool = struct { name: []const u8, path: []const u8, libc: bool = false };
    for ([_]Tool{
        .{ .name = "compile", .path = "codemode-platform/compile.zig" },
        .{ .name = "launch", .path = "platform/codemode/launch.zig", .libc = true },
    }) |tool| {
        const exe = b.addExecutable(.{
            .name = tool.name,
            .linkage = .static,
            .root_module = b.createModule(.{
                .root_source_file = b.path(tool.path),
                .target = target,
                .optimize = .small,
                .link_libc = tool.libc,
            }),
        });
        if (std.mem.eql(u8, tool.name, "launch")) {
            const options = b.addOptions();
            const toolbox = b.graph.environ_map.get("BIRDCAGE_BASH_TOOLBOX") orelse
                std.process.fatal("BIRDCAGE_BASH_TOOLBOX missing; build in the Nix dev shell", .{});
            options.addOption([]const u8, "toolbox", toolbox);
            exe.root_module.addOptions("bash_config", options);
        }
        const step = b.addInstallFileWithDir(exe.getEmittedBin(), .prefix, b.fmt("codemode/{s}", .{tool.name}));
        b.getInstallStep().dependOn(&step.step);
    }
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
