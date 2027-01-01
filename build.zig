const std = @import("std");

pub fn build(b: *std.Build) void {
    const roc = Roc.init(b);
    const config_only = b.option(bool, "config-only", "Configure without server dependencies") orelse false;
    const config = b.step("config", "Generate or check project configuration");
    config.dependOn(runConfig(roc));
    if (config_only) {
        b.default_step = config;
        return;
    }

    const pkg_config = envOr(b, "PKG_CONFIG", "pkg-config");
    requirePkg(b, pkg_config, "libcurl", "7.85");
    requirePkg(b, pkg_config, "sqlite3", "3.53.0");

    const wasm_lib = requiredEnv(b, "WASMTIME_LIB");
    const wasm_api = wasmtimeApi(b);
    const install = b.getInstallStep();

    const archive = rocServerArchive(roc, config);
    const host = nativeHost(b, pkg_config, wasm_api, roc);
    const name = "birdcage-server";
    const server = linkWithHost(b, pkg_config, wasm_lib, host, archive, name);
    install.dependOn(&b.addInstallFileWithDir(server, .prefix, name).step);

    const bridge = wasmBridge(b, roc);
    const bridge_install = b.addInstallFileWithDir(bridge, .prefix, "repl/wasm-host.o");
    bridge_install.step.dependOn(config);
    install.dependOn(&bridge_install.step);

    const wasm_tests = addWasmTests(b, wasm_api, wasm_lib);
    addTests(b, install, wasm_tests, roc);
}

fn runConfig(roc: Roc) *std.Build.Step {
    const b = roc.b;
    const host = b.addObject(.{
        .name = "roc-config-host",
        .root_module = b.createModule(.{
            .root_source_file = b.path("lib/roc-config/host.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl }),
            .optimize = .ReleaseSmall,
            .imports = &.{.{ .name = "abi", .module = b.createModule(.{
                .root_source_file = roc.bindings("lib/roc-config"),
            }) }},
        }),
    });
    host.bundle_compiler_rt = true;

    const stage = b.addSystemCommand(&.{ "install", "-DC", "-m644" });
    stage.setCwd(b.path("."));
    stage.addFileArg(host.getEmittedBin());
    stage.addArg("lib/roc-config/targets/x64musl/host.o");

    const run = roc.command("run");
    run.setName("render project config");
    run.addArg("--opt=interpreter");
    run.addFileArg(b.path("config/main.roc"));
    run.addPassthruArgs();
    run.step.dependOn(&stage.step);
    return &run.step;
}

fn nativeHost(b: *std.Build, pkg_config: []const u8, wasm_api: *std.Build.Module, roc: Roc) *std.Build.Step.Compile {
    const native = b.addTranslateC(.{
        .root_source_file = b.path("platform/webserver/native.h"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    native.addCFlags(pkgFlags(b, pkg_config, "--cflags"));

    const abi = b.createModule(.{
        .root_source_file = roc.bindings("platform/webserver"),
    });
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
    return host;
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

fn addTests(b: *std.Build, install: *std.Build.Step, wasm_tests: *std.Build.Step, roc: Roc) void {
    const step = b.step("test", "Run the Birdcage test suite");
    step.dependOn(wasm_tests);

    for ([_][]const u8{
        "config/main.roc",
        "scripts/sqlc_gen_roc.roc",
        "src/core/main.roc",
        "src/webserver/main.roc",
        "src/repl-protocol/ToolRequest.roc",
    }) |root| {
        const run = roc.command("test");
        run.setName(b.fmt("roc test {s}", .{root}));
        run.addFileArg(b.path(root));
        run.step.dependOn(install);
        step.dependOn(&run.step);
    }

    const scheduler = b.addSystemCommand(&.{ "timeout", "60", b.graph.zig_exe, "test", "-lc" });
    scheduler.setName("test scheduler");
    scheduler.setCwd(b.path("."));
    scheduler.addFileArg(b.path("platform/webserver/scheduler_test.zig"));
    step.dependOn(&scheduler.step);
}

fn addWasmTests(b: *std.Build, api: *std.Build.Module, libs: []const u8) *std.Build.Step {
    const step = b.step("test-wasm", "Test the Wasm runtime");
    const tests = b.createModule(.{
        .root_source_file = b.path("platform/webserver/wasm_runtime.zig"),
        .target = b.graph.host,
        .link_libc = true,
        .imports = &.{.{ .name = "wasmtime", .module = api }},
    });
    tests.addLibraryPath(.{ .cwd_relative = libs });
    tests.addRPath(.{ .cwd_relative = libs });
    tests.linkSystemLibrary("wasmtime", .{ .use_pkg_config = .no });
    step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = tests })).step);
    return step;
}

fn rocServerArchive(roc: Roc, config: *std.Build.Step) std.Build.LazyPath {
    const b = roc.b;
    const migrations = roc.command("run");
    migrations.addFileArg(b.path("scripts/migration.roc"));
    migrations.addArg("generate");

    const queries = generateQueries(roc, config, &migrations.step);
    const snapshot = b.addWriteFiles();
    snapshot.step.dependOn(queries);
    for ([_][]const u8{ "src", "platform", "migrations" }) |dir| {
        _ = snapshot.addCopyDirectory(b.path(dir), dir, .{ .include_extensions = &.{ ".roc", ".sql" } });
    }

    const compile = roc.command("build");
    compile.addArgs(&.{ "--opt=dev", "--target=x64glibc" });
    const archive = compile.addPrefixedOutputFileArg("--output=", "libserver.a");
    compile.addFileArg(snapshot.getDirectory().path(b, "src/webserver/main.roc"));
    return archive;
}

fn generateQueries(roc: Roc, config: *std.Build.Step, migrations: *std.Build.Step) *std.Build.Step {
    const b = roc.b;
    const compile = roc.command("build");
    compile.addFileInput(b.path(".tools/roc/pins"));
    const plugin = compile.addPrefixedOutputFileArg("--output=", "sqlc-gen-roc");
    compile.addFileArg(b.path("scripts/sqlc_gen_roc.roc"));

    // sqlc.yaml uses a fixed plugin path, independent of Zig's install prefix.
    const stage = b.addSystemCommand(&.{ "install", "-DC", "-m755" });
    stage.setCwd(b.path("."));
    stage.addFileArg(plugin);
    stage.addArg("build/sqlc-gen-roc");

    const inputs = b.addWriteFiles();
    inputs.step.dependOn(config);
    _ = inputs.addCopyFile(b.path("sqlc.yaml"), "sqlc.yaml");
    for ([_][]const u8{ "src/core/sql", "migrations" }) |dir| {
        _ = inputs.addCopyDirectory(b.path(dir), dir, .{});
    }

    const generate =
        \\work=$(mktemp -d)
        \\trap 'rm -rf -- "$work"' EXIT
        \\cp -R . "$work"
        \\mkdir -p "$work/build" "$work/.tools/roc"
        \\ln -s "$2" "$work/build/sqlc-gen-roc"
        \\ln -s "$3" "$work/.tools/roc/roc"
        \\(cd "$work" && "$1" generate)
        \\cp "$work/build/Queries.roc" "$4"
    ;
    const sqlc = b.addSystemCommand(&.{ "sh", "-ec", generate, "sqlc" });
    sqlc.setName("generate SQL queries");
    sqlc.setCwd(inputs.getDirectory());
    sqlc.step.dependOn(migrations);
    sqlc.step.dependOn(&stage.step);
    sqlc.addFileArg2(b.path(".tools/sqlc"), .{ .make_absolute = true });
    sqlc.addFileArg2(plugin, .{ .make_absolute = true });
    sqlc.addFileArg2(b.path(".tools/roc/roc"), .{ .make_absolute = true });
    const queries = sqlc.addOutputFileArg("Queries.roc");

    const copy = b.addSystemCommand(&.{ "install", "-C", "-m644" });
    copy.setCwd(b.path("."));
    copy.addFileArg(queries);
    copy.addArg("src/core/Queries.roc");
    return &copy.step;
}

const Roc = struct {
    b: *std.Build,
    setup: *std.Build.Step,

    fn init(b: *std.Build) Roc {
        const setup = b.addSystemCommand(&.{ "bash", "scripts/setup.sh" });
        setup.setCwd(b.path("."));
        setup.setName("set up Roc and sqlc");
        return .{ .b = b, .setup = &setup.step };
    }

    fn command(self: Roc, verb: []const u8) *std.Build.Step.Run {
        const roc = ".tools/roc/roc";
        const run = self.b.addSystemCommand(&.{ roc, verb });
        run.setCwd(self.b.path("."));
        run.addFileInput(self.b.path(roc));
        run.step.dependOn(self.setup);
        return run;
    }

    fn bindings(self: Roc, platform_dir: []const u8) std.Build.LazyPath {
        const b = self.b;
        const sources = b.addWriteFiles().addCopyDirectory(b.path(platform_dir), "platform", .{
            .include_extensions = &.{ ".roc", ".sql" },
        });
        const glue = self.command("glue");
        glue.addFileArg(b.path(".tools/roc/ZigGlue.roc"));
        const generated = glue.addOutputDirectoryArg("glue").path(b, "roc_platform_abi.zig");
        glue.addFileArg(sources.path(b, "main.roc"));
        return generated;
    }
};

fn wasmBridge(b: *std.Build, roc: Roc) std.Build.LazyPath {
    // Both platforms have the same entrypoint and wire ABI; one bridge serves both.
    const bindings = roc.bindings("platform/repl/worker");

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
