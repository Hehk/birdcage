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
    const helpers = addCodemodeArtifacts(b);
    const wasm_bridge = wasmBridge(b);
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(wasm_bridge, .prefix, "codemode/wasm-host.o").step);
    const wasm_lib = requiredEnv(b, "WASMTIME_LIB");
    const wasm_api = wasmtimeApi(b);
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
                .{ .name = "wasmtime", .module = wasm_api },
            },
        }),
    });
    host.bundle_compiler_rt = true;

    const name = "birdcage-server";
    const server = linkWithHost(b, pkg_config, wasm_lib, host, b.path("build/libserver.a"), name);
    const install = b.addInstallFileWithDir(server, .prefix, name);
    b.getInstallStep().dependOn(&install.step);
    addWasmTests(b, wasm_api, wasm_lib, pkg_config, host, wasmFixture(b, helpers, wasm_bridge));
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

fn addWasmTests(b: *std.Build, api: *std.Build.Module, libs: []const u8, pkg_config: []const u8, host: *std.Build.Step.Compile, fixture: std.Build.LazyPath) void {
    const step = b.step("test-wasm", "Test Wasm.eval on the Birdcage platform");
    const tests = b.createModule(.{
        .root_source_file = b.path("platform/codemode/wasm.zig"),
        .target = b.graph.host,
        .link_libc = true,
        .imports = &.{.{ .name = "wasmtime", .module = api }},
    });
    tests.addLibraryPath(.{ .cwd_relative = libs });
    tests.addRPath(.{ .cwd_relative = libs });
    tests.linkSystemLibrary("wasmtime", .{ .use_pkg_config = .no });
    tests.addAnonymousImport("read_fixture.wasm", .{ .root_source_file = fixture });
    step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = tests })).step);

    const files = b.addWriteFiles();
    const platform = files.addCopyDirectory(b.path("platform"), "platform", .{ .include_extensions = &.{".roc"} });
    const app = files.addCopyFile(b.path("tests/wasm_eval.roc"), "tests/wasm_eval.roc");
    _ = files.addCopyFile(b.path("tests/read_fixture.roc-body"), "tests/read_fixture.roc-body");
    _ = files.addCopyDirectory(b.path("src/codemode-protocol"), "src/codemode-protocol", .{ .include_extensions = &.{".roc"} });
    _ = files.addCopyDirectory(b.path("src/core"), "src/core", .{ .include_extensions = &.{".roc"} });
    const archive = rocArchive(b, app, &.{platform.path(b, "main.roc")}, "x64glibc", "wasm_eval.a");
    const executable = linkWithHost(b, pkg_config, libs, host, archive, "wasm-eval-test");
    const run = b.addSystemCommand(&.{ "sh", "-c", "tmp=$(mktemp -d) || exit; trap 'rm -rf -- \"$tmp\"' EXIT; timeout 30 \"$1\" \"$2\" \"$tmp\" && test -f \"$tmp/codemode.wasm\" && test -f \"$tmp/codemode.jsonl\"", "wasm-eval-test" });
    run.addFileArg(executable);
    run.addArg("workspace/café-\"quoted\"-\\name.txt");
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

fn rocArchive(b: *std.Build, app: std.Build.LazyPath, inputs: []const std.Build.LazyPath, target: []const u8, name: []const u8) std.Build.LazyPath {
    const roc = ".tools/roc/roc";
    const compile = b.addSystemCommand(&.{ roc, "build", b.fmt("--target={s}", .{target}), "--opt=dev" });
    compile.addFileInput(b.path(roc));
    const archive = compile.addPrefixedOutputFileArg("--output=", name);
    compile.addFileArg(app);
    for (inputs) |input| compile.addFileInput(input);
    return archive;
}

fn wasmFixture(b: *std.Build, helpers: CodemodeHelpers, bridge: std.Build.LazyPath) std.Build.LazyPath {
    const run = b.addSystemCommand(&.{ "sh", "-c", "\"$1\" compile_wasm \"$$\" \"$2\" \"$3\"; exit $?", "compile-wasm" });
    run.addArtifactArg(helpers.launch);
    run.addArtifactArg(helpers.compile);
    run.addFileArg(bridge);
    run.addFileInput(b.path("codemode-platform/wasm/main.roc"));
    run.addFileInput(b.path("codemode-platform/wasm/Tools.roc"));
    run.addFileInput(b.path(".tools/roc/roc"));
    run.setStdIn(.{ .lazy_path = b.path("tests/read_fixture.roc-body") });
    return run.captureStdOut(.{ .basename = "read_fixture.wasm" });
}

fn wasmBridge(b: *std.Build) std.Build.LazyPath {
    const platform = b.path("codemode-platform/wasm/main.roc");
    const inputs = [_]std.Build.LazyPath{
        platform,
        b.path("codemode-platform/wasm/Tools.roc"),
    };
    const bindings = rocBindings(b, platform, &inputs);

    const bridge = b.addObject(.{
        .name = "codemode-wasm-bridge",
        .root_module = b.createModule(.{
            .root_source_file = b.path("codemode-platform/wasm/bridge.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
            .optimize = .small,
            .imports = &.{.{ .name = "abi", .module = b.createModule(.{ .root_source_file = bindings }) }},
        }),
    });
    return bridge.getEmittedBin();
}

const CodemodeHelpers = struct { compile: *std.Build.Step.Compile, launch: *std.Build.Step.Compile };

fn addCodemodeArtifacts(b: *std.Build) CodemodeHelpers {
    const target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl });
    var helpers: CodemodeHelpers = undefined;
    const Tool = struct { name: []const u8, path: []const u8, libc: bool = false };
    inline for ([_]Tool{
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
        @field(helpers, tool.name) = exe;
        const step = b.addInstallFileWithDir(exe.getEmittedBin(), .prefix, b.fmt("codemode/{s}", .{tool.name}));
        b.getInstallStep().dependOn(&step.step);
    }
    return helpers;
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
