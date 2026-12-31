const std = @import("std");

pub fn build(b: *std.Build) void {
    const pkg_config = envOr(b, "PKG_CONFIG", "pkg-config");
    requirePkg(b, pkg_config, "libcurl", "7.85");
    requirePkg(b, pkg_config, "sqlite3", "3.53.0");

    const native = b.addTranslateC(.{
        .root_source_file = b.path("platform/webserver/native.h"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    native.addCFlags(pkgFlags(b, pkg_config, "--cflags"));

    const abi = b.createModule(.{
        .root_source_file = b.path("build/roc_platform_abi.zig"),
    });
    const wasm_bridge = wasmBridge(b);
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(wasm_bridge, .prefix, "repl/wasm-host.o").step);
    const wasm_lib = requiredEnv(b, "WASMTIME_LIB");
    const wasm_api = wasmtimeApi(b);
    const host = b.addObject(.{
        .name = "birdcage-host",
        .root_module = b.createModule(.{
            .root_source_file = b.path("platform/webserver/host.zig"),
            .target = b.graph.host,
            .link_libc = true,
            .pic = true,
            .imports = &.{
                .{ .name = "abi", .module = abi },
                .{ .name = "native", .module = native.createModule() },
                .{ .name = "wasmtime", .module = wasm_api },
            },
        }),
    });
    host.bundle_compiler_rt = true;

    const name = "birdcage-server";
    const server = linkWithHost(b, pkg_config, wasm_lib, host, b.path("build/libserver.a"), name);
    const install = b.addInstallFileWithDir(server, .prefix, name);
    b.getInstallStep().dependOn(&install.step);
    addWasmTest(b, wasm_api, wasm_lib, b.step("test-wasm", "Test the Wasm runtime"), "platform/webserver/wasm_runtime.zig");
    const interpreter_tests = b.step("test-interpreter", "Test REPL integration with the built interpreter");
    addWasmTest(b, wasm_api, wasm_lib, interpreter_tests, "platform/webserver/interpreter_test.zig");
    addReplIntegration(b, pkg_config, wasm_lib, host, interpreter_tests);
}

fn linkWithHost(b: *std.Build, pkg_config: []const u8, wasm_lib: []const u8, host: *std.Build.Step.Compile, app: std.Build.LazyPath, name: []const u8) std.Build.LazyPath {
    const link = b.addSystemCommand(&.{envOr(b, "CC", "cc")});
    link.addFileArg(host.getEmittedBin());
    link.addFileArg(app);
    link.addArgs(pkgFlags(b, pkg_config, "--libs"));
    link.addArgs(&.{ "-L", wasm_lib, "-Xlinker", "-rpath", "-Xlinker", wasm_lib, "-lwasmtime" });
    link.addArgs(&.{ "-no-pie", "-Wl,-z,noexecstack", "-lm", "-o" });
    return link.addOutputFileArg(name);
}

fn wasmtimeApi(b: *std.Build) *std.Build.Module {
    const headers = requiredEnv(b, "WASMTIME_INCLUDE");
    const api = b.addTranslateC(.{
        .root_source_file = .{ .cwd_relative = b.pathJoin(&.{ headers, "wasmtime.h" }) },
        .target = b.graph.host,
        .optimize = .Debug,
    });
    api.addIncludePath(.{ .cwd_relative = headers });
    return api.createModule();
}

fn addReplIntegration(b: *std.Build, pkg_config: []const u8, wasm_lib: []const u8, host: *std.Build.Step.Compile, step: *std.Build.Step) void {
    const roc = b.addSystemCommand(&.{ ".tools/roc/roc", "build", "--opt=dev", "--target=x64glibc" });
    roc.has_side_effects = true;
    const app = roc.addPrefixedOutputFileArg("--output=", "librepl-integration.a");
    roc.addFileArg(b.path("src/core/ReplIntegration.roc"));
    const server = linkWithHost(b, pkg_config, wasm_lib, host, app, "repl-integration");
    const run = b.addSystemCommand(&.{"bash"});
    run.addFileArg(b.path("platform/webserver/test-repl.sh"));
    run.addFileArg(server);
    step.dependOn(&run.step);
}

fn addWasmTest(b: *std.Build, api: *std.Build.Module, libs: []const u8, step: *std.Build.Step, path: []const u8) void {
    const tests = b.createModule(.{
        .root_source_file = b.path(path),
        .target = b.graph.host,
        .link_libc = true,
        .imports = &.{.{ .name = "wasmtime", .module = api }},
    });
    tests.addLibraryPath(.{ .cwd_relative = libs });
    tests.addRPath(.{ .cwd_relative = libs });
    tests.linkSystemLibrary("wasmtime", .{ .use_pkg_config = .no });
    const run = b.addRunArtifact(b.addTest(.{ .root_module = tests }));
    for ([_][]const u8{ ".tools/roc/roc", "build/repl/wasm-host.o", "platform/repl/worker/main.roc", "platform/repl/worker/Tools.roc" }) |input| {
        run.addFileInput(b.path(input));
    }
    step.dependOn(&run.step);
}

fn rocBindings(b: *std.Build, platform: std.Build.LazyPath, inputs: []const std.Build.LazyPath) std.Build.LazyPath {
    const roc = ".tools/roc/roc";
    const glue = b.addSystemCommand(&.{ roc, "glue" });
    glue.addFileInput(b.path(roc));
    glue.addFileArg(b.path(".tools/roc/ZigGlue.roc"));
    const bindings = glue.addOutputDirectoryArg("glue").path(b, "roc_platform_abi.zig");
    glue.addFileArg(platform);
    for (inputs) |input| glue.addFileInput(input);
    return bindings;
}

fn wasmBridge(b: *std.Build) std.Build.LazyPath {
    // Both platforms have the same entrypoint and wire ABI; one bridge serves both.
    const platform = b.path("platform/repl/worker/main.roc");
    const inputs = [_]std.Build.LazyPath{
        platform,
        b.path("platform/repl/worker/Tools.roc"),
    };
    const bindings = rocBindings(b, platform, &inputs);

    const bridge = b.addObject(.{
        .name = "repl-wasm-bridge",
        .root_module = b.createModule(.{
            .root_source_file = b.path("platform/repl/bridge.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
            .optimize = .small,
            .imports = &.{.{ .name = "abi", .module = b.createModule(.{ .root_source_file = bindings }) }},
        }),
    });
    return bridge.getEmittedBin();
}

fn requiredEnv(b: *std.Build, name: []const u8) []const u8 {
    return b.graph.environ_map.get(name) orelse std.process.fatal("{s} missing; build in the Nix dev shell", .{name});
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
