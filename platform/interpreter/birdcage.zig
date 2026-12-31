// Compile-and-run sequence adapted from Roc's echo_platform/runner.zig.
// Roc: Copyright © 2019 Richard Feldman and subsequent Roc authors (roc-lang.org/authors), UPL-1.0.
const std = @import("std");
const compile = @import("compile");
const check = @import("check");
const eval = @import("eval");
const lir = @import("lir");
const reporting = @import("reporting");
const tools = @import("tools.zig");
const SourceFiles = @import("source_files.zig");

const Interpreter = eval.LirInterpreter;
const Allocator = std.mem.Allocator;
const max_bytes = 16 * 1024;
// LIR image references are offsets into one contiguous allocation (see Roc's compile/README.md).
var heap: [128 * 1024 * 1024]u8 align(16) = undefined;
var input: [max_bytes]u8 = undefined;
var output: [max_bytes]u8 = undefined;
var output_len: usize = 0;
var running = false;

pub const std_options: std.Options = .{ .logFn = discardLog };
fn discardLog(comptime _: std.log.Level, comptime _: @TypeOf(.enum_literal), comptime _: []const u8, _: anytype) void {}

export fn input_ptr() usize {
    return @intFromPtr(&input);
}

export fn run(role: u32, len: u32) u64 {
    if (running) return pack(true, "Interpreter is already running");
    running = true;
    defer running = false;
    output_len = 0;

    const selected = std.enums.fromInt(SourceFiles.Role, role) orelse return fail("Invalid interpreter role");
    if (len > input.len) return fail("Source exceeds 16384 bytes");
    const source = input[0..len];
    if (!std.unicode.utf8ValidateSlice(source)) return fail("Source is not valid UTF-8");

    var arena = std.heap.FixedBufferAllocator.init(&heap);
    return compileAndRun(&arena, selected, source) catch |err| {
        if (output_len == 0) appendDiagnostic(@errorName(err));
        return pack(true, output[0..output_len]);
    };
}

fn pack(is_err: bool, bytes: []const u8) u64 {
    return (@as(u64, @intFromBool(is_err)) << 63) | (@as(u64, bytes.len) << 32) | @intFromPtr(bytes.ptr);
}

fn fail(message: []const u8) u64 {
    appendDiagnostic(message);
    return pack(true, output[0..output_len]);
}

fn appendDiagnostic(bytes: []const u8) void {
    var len = @min(bytes.len, output.len - output_len);
    while (len > 0 and len < bytes.len and bytes[len] & 0xc0 == 0x80) len -= 1;
    @memcpy(output[output_len..][0..len], bytes[0..len]);
    output_len += len;
}

fn compileAndRun(arena: *std.heap.FixedBufferAllocator, role: SourceFiles.Role, body: []const u8) !u64 {
    const gpa = arena.allocator();
    const header = "app [main!] { pf: platform \"platform/main.roc\" }\nimport pf.Tools\nmain! = |_input| {\n";
    const indent = "    ";
    const footer = "\n}\n";
    const lines = 1 + std.mem.countScalar(u8, body, '\n');
    const app = try gpa.alloc(u8, header.len + indent.len * lines + body.len + footer.len);
    var writer = std.Io.Writer.fixed(app);
    try writer.writeAll(header);
    var split = std.mem.splitScalar(u8, body, '\n');
    while (split.next()) |line| {
        try writer.writeAll(indent);
        try writer.writeAll(line);
        if (split.index != null) try writer.writeByte('\n');
    }
    const body_end = writer.buffered().len;
    try writer.writeAll(footer);

    var files: SourceFiles = .{ .app = app, .role = role };
    var build = try compile.BuildEnv.init(gpa, .single_threaded, 1, .wasm32, "/app", .failing);
    defer build.deinit();
    build.setSyntheticRootSourceMappingWithLineOffset("repl.roc", app[header.len..body_end], header.len, 3);
    build.filesystem = files.io(gpa);
    build.discoverDependencies(SourceFiles.app_path) catch |err| {
        _ = try emitErrors(&build, gpa);
        return err;
    };
    build.compileDiscovered() catch |err| {
        _ = try emitErrors(&build, gpa);
        return err;
    };
    if (try emitErrors(&build, gpa)) return error.CompilationFailed;

    const root = build.getExecutableRootSemanticData() orelse return error.MissingCheckedEntrypoint;
    const artifact = root.checked_artifact orelse return error.MissingCheckedEntrypoint;
    const imports = try build.collectImportedArtifactViews(gpa, artifact);
    const relations = try build.collectRelationArtifactViews(gpa, artifact);
    const modules: lir.CheckedPipeline.CheckedModuleSet = .{
        .root = check.CheckedArtifact.loweringViewWithRelations(artifact, relations),
        .imports = imports,
    };
    const roots = try lir.CheckedPipeline.selectPlatformEntrypointRoots(gpa, artifact.root_requests.runtime_requests);
    var lowered = try lir.CheckedPipeline.lowerCheckedModulesToLir(gpa, modules, .{ .requests = roots }, .{ .target_usize = .u32 });
    defer lowered.deinit();

    const entrypoints = try lowered.platformEntrypoints(gpa);
    const image_header = try gpa.create(lir.LirImage.Header);
    const data = try eval.buildStaticDataForWidth(gpa, .{ .root = modules.root, .imports = imports }, &lowered, .u32, .{});
    defer eval.deinitStaticData(gpa, data);
    const image = try lir.LirImage.referenceProgramWithStaticDataInBuffer(gpa, arena.buffer.ptr, arena.buffer.len, &lowered.lir_result, entrypoints, data);
    try image.fillHeader(image_header, arena.end_index);
    var view = try lir.LirImage.viewMappedImage(image_header, arena.buffer.ptr, arena.end_index, .u32);
    defer view.deinit();
    return execute(gpa, &view);
}

fn emitErrors(build: *compile.BuildEnv, gpa: Allocator) !bool {
    const drained = try build.drainReports();
    defer build.freeDrainedReports(drained);
    var failed = false;
    for (drained) |module| {
        for (module.reports) |*report| {
            if (!report.severity.isError()) continue;
            failed = true;
            var writer: std.Io.Writer.Allocating = .init(gpa);
            defer writer.deinit();
            var config = reporting.ReportingConfig.initColorTerminal();
            config.color_preference = .never;
            config.is_tty = false;
            reporting.renderReportToTerminal(report, &writer.writer, reporting.ColorPalette.NO_COLOR, config) catch continue;
            appendDiagnostic(writer.written());
        }
    }
    return failed;
}

fn execute(gpa: Allocator, view: *const lir.LirImage.ProgramView) !u64 {
    var host: tools.Host = .{ .allocator = gpa };
    var ops = host.rocOps();
    var data = try eval.InterpreterStaticData.init(gpa, view.static_data, view.static_data_value_count);
    defer data.deinit();
    var strings = try Interpreter.buildStaticStrings(gpa, &view.store);
    defer strings.deinit();
    var interpreter = try Interpreter.initWithHostedCallHandler(gpa, &view.store, &view.layouts, strings.view(), &ops, .{
        .context = &ops,
        .dispatch = tools.dispatch,
    });
    defer interpreter.deinit();
    data.install(&interpreter);
    data.ownByInterpreter(&interpreter);

    const entry = for (view.platform_entrypoints) |entry| {
        if (entry.ordinal == 0) break entry;
    } else return error.EntrypointNotFound;
    const proc = view.store.getProcSpec(entry.root_proc);
    if (!tools.isResult(&view.layouts, proc.ret_layout)) return error.InvalidEntrypointResult;
    var result: tools.Result = undefined;
    _ = interpreter.runEntrypoint(view, 0, null, &result) catch |err| {
        if (err == error.Crash) {
            appendDiagnostic(interpreter.getCrashMessage());
        } else if (interpreter.getRuntimeErrorMessage()) |message| {
            appendDiagnostic(message);
        }
        return err;
    };
    defer result.text.decref(&ops);
    if (interpreter.getExpectFailures().len != 0) return fail(interpreter.getExpectFailures()[0].message);
    if (host.expect_failed) return fail("Roc expect failed");
    const bytes = result.text.asSlice();
    if (bytes.len > output.len) return fail("Result exceeds 16384 bytes");
    @memcpy(output[0..bytes.len], bytes);
    return pack(result.tag == .err, output[0..bytes.len]);
}
