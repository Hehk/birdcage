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

fn run(i: runtime.Interpreter, role: runtime.Role, source: []const u8, budget: u64) !*runtime.Invocation {
    var buffer: [runtime.max_recipe_bytes]u8 = undefined;
    return i.start(try i.recipe(&buffer, role, source), role, budget);
}

test "real interpreter suspends, resumes, replays, cancels and isolates roles" {
    var cache: runtime.InterpreterCache = .{};
    defer cache.deinit();
    const artifact = testing.environ.getPosix("BIRDCAGE_TEST_INTERPRETER") orelse "build/repl/interpreter.wasm";
    const i = try cache.get(testing.io, .cwd(), artifact);
    const worker = "_ = Tools.write!(\"note\", \"snow 雪\")?\nTools.read!(\"note\")";
    const router = "Tools.send_to_session!(\"child\", \"hello\")";
    var buffer: [runtime.max_recipe_bytes]u8 = undefined;
    const recipe = try i.recipe(&buffer, .worker, worker);
    try testing.expect(recipe.len < worker.len + 64);
    try testing.expectError(error.InterpreterRoleMismatch, i.start(recipe, .router, fuel));

    for (0..2) |_| {
        const call = try i.start(recipe, .worker, fuel);
        defer call.deinit();
        try expectRequest(try call.poll(), "{\"v\":1,\"tool\":\"write\",\"path\":\"note\",\"content\":\"snow 雪\"}");
        try expectRequest(try call.resumeWith("Wrote note", true), "{\"v\":1,\"tool\":\"read\",\"path\":\"note\"}");
        try expectDone(try call.resumeWith("snow 雪", true), true, "snow 雪");
        try testing.expect(try call.remainingFuel() < fuel);
    }
    {
        const cancelled = try run(i, .router, router, fuel);
        defer cancelled.deinit();
        try expectRequest(try cancelled.poll(), "{\"v\":1,\"tool\":\"send_to_session\",\"session_id\":\"child\",\"text\":\"hello\"}");
    }
    {
        const call = try run(i, .router, router, fuel);
        defer call.deinit();
        try expectRequest(try call.poll(), "{\"v\":1,\"tool\":\"send_to_session\",\"session_id\":\"child\",\"text\":\"hello\"}");
        try expectDone(try call.resumeWith("not found", false), false, "\"not found\"");
    }
    const bad = try run(i, .router, "Tools.write!(\"note\", \"no\")", fuel);
    defer bad.deinit();
    const step = try bad.poll();
    try testing.expect(step == .done and !step.done.ok);
    try testing.expect(std.mem.indexOf(u8, step.done.bytes, "repl.roc") != null);
    try testing.expect(std.mem.indexOf(u8, step.done.bytes, "write!") != null);

    const limited = try run(i, .worker, worker, 100_000);
    defer limited.deinit();
    try testing.expectError(error.OutOfFuel, limited.poll());
}
