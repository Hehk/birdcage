const std = @import("std");
const runtime = @import("wasm_runtime.zig");
const testing = std.testing;
const fuel = runtime.interpreter_fuel;

fn expectDone(step: runtime.Step, ok: bool, text: []const u8) !void {
    try testing.expect(step == .done);
    try testing.expectEqual(ok, step.done.ok);
    try testing.expectEqualStrings(text, step.done.bytes);
}

fn expectRequest(step: runtime.Step, text: []const u8) !void {
    try testing.expect(step == .next);
    try testing.expectEqualStrings(text, step.next);
}

fn run(cache: *runtime.InterpreterCache, artifact: []const u8, role: runtime.Role, source: []const u8) !*runtime.Invocation {
    var buffer: [runtime.max_recipe_bytes]u8 = undefined;
    const recipe = try cache.prepare(testing.io, .cwd(), artifact, &buffer, role, source);
    return cache.start(testing.io, .cwd(), artifact, recipe, role);
}

test "real interpreter suspends, resumes, replays, cancels and isolates roles" {
    var cache: runtime.InterpreterCache = .{};
    defer cache.deinit();
    const artifact = testing.environ.getPosix("BIRDCAGE_TEST_INTERPRETER") orelse "build/repl/interpreter.wasm";
    const worker = "_ = Tools.write!(\"note\", \"snow 雪\")?\nTools.read!(\"note\")";
    const router = "Tools.send_to_session!(\"child\", \"hello\")";
    var buffer: [runtime.max_recipe_bytes]u8 = undefined;
    const recipe = try cache.prepare(testing.io, .cwd(), artifact, &buffer, .worker, worker);
    try testing.expect(recipe.len < worker.len + 64);
    try testing.expectError(error.InterpreterRoleMismatch, cache.start(testing.io, .cwd(), artifact, recipe, .router));

    for (0..2) |_| {
        const call = try cache.start(testing.io, .cwd(), artifact, recipe, .worker);
        defer call.deinit();
        try expectRequest(try call.poll(), "{\"v\":1,\"tool\":\"write\",\"path\":\"note\",\"content\":\"snow 雪\"}");
        try expectRequest(try call.resumeWith("Wrote note", true), "{\"v\":1,\"tool\":\"read\",\"path\":\"note\"}");
        try expectDone(try call.resumeWith("snow 雪", true), true, "snow 雪");
        try testing.expect(try call.remainingFuel() < fuel);
    }
    {
        const cancelled = try run(&cache, artifact, .router, router);
        defer cancelled.deinit();
        try expectRequest(try cancelled.poll(), "{\"v\":1,\"tool\":\"send_to_session\",\"session_id\":\"child\",\"text\":\"hello\"}");
    }
    {
        const call = try run(&cache, artifact, .router, router);
        defer call.deinit();
        try expectRequest(try call.poll(), "{\"v\":1,\"tool\":\"send_to_session\",\"session_id\":\"child\",\"text\":\"hello\"}");
        try expectDone(try call.resumeWith("not found", false), false, "\"not found\"");
    }
    {
        const bad = try run(&cache, artifact, .router, "Tools.write!(\"note\", \"no\")");
        defer bad.deinit();
        const step = try bad.poll();
        try testing.expect(step == .done and !step.done.ok);
        try testing.expect(std.mem.indexOf(u8, step.done.bytes, "repl.roc") != null);
        try testing.expect(std.mem.indexOf(u8, step.done.bytes, "write!") != null);
    }
    cache.deinit();

    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, artifact, testing.allocator, .limited(runtime.max_interpreter_bytes));
    defer testing.allocator.free(bytes);
    const i = try runtime.Interpreter.init(bytes);
    defer i.deinit();
    const limited = try i.start(recipe, .worker, 100_000);
    defer limited.deinit();
    try testing.expectError(error.OutOfFuel, limited.poll());
}
