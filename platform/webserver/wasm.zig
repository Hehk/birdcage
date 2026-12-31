const std = @import("std");
const h = @import("common.zig");
const runtime = @import("wasm_runtime.zig");
const Eval = h.abi.WasmEvalResult;
const Resume = h.abi.WasmResumeResult;
const Step = h.abi.DoneOrNext;

const Suspended = struct { token: u64, call: *runtime.Invocation };
// Hosted effects run on the orchestration thread and do not yield within Zig.
var suspended: [32]?Suspended = @splat(null);
var last_token: u64 = 0;
var interpreter_cache: runtime.InterpreterCache = .{};
const interpreter_path = "build/repl/interpreter.wasm";

pub fn deinit() void {
    for (&suspended) |*slot| {
        if (slot.*) |entry| entry.call.deinit();
        slot.* = null;
    }
    interpreter_cache.deinit();
}

export fn roc_wasm_prepare_interpreter(role: u8, source: h.Str) h.abi.WasmPrepare_interpreterResult {
    defer source.decref(&h.host);
    const Result = h.abi.WasmPrepare_interpreterResult;
    const role_tag = std.enums.fromInt(runtime.Role, role) orelse return h.fail(Result, h.str("InvalidInterpreterRole"));
    var buffer: [runtime.max_recipe_bytes]u8 = undefined;
    const recipe = interpreter_cache.prepare(h.io, .cwd(), interpreter_path, &buffer, role_tag, source.asSlice()) catch |err| return h.fail(Result, h.str(@errorName(err)));
    const bytes = h.Bytes.allocate(recipe.len, &h.host);
    @memcpy(bytes.elements_ptr.?[0..recipe.len], recipe);
    return h.ok(Result, bytes);
}

fn start(bundle: []const u8, request: h.abi.WasmEvalArg1, role: u8) !*runtime.Invocation {
    if (runtime.isRecipe(bundle)) {
        const role_tag = std.enums.fromInt(runtime.Role, role) orelse return error.InvalidInterpreterRole;
        return interpreter_cache.start(h.io, .cwd(), interpreter_path, bundle, role_tag);
    }
    return runtime.Invocation.start(bundle, request.namespace.asSlice(), request.name.asSlice(), 1_000_000);
}

fn evalFailure(err: anyerror) Eval {
    return switch (err) {
        error.GuestTrapped, error.OutOfFuel, error.CallFailed => h.ok(Eval, done(false, @errorName(err))),
        error.BundleTooLarge,
        error.InvalidModule,
        error.InvalidMemory,
        error.InvalidEntrypoint,
        error.LinkFailed,
        error.InvalidInterpreterRecipe,
        error.InvalidInterpreterSource,
        error.InvalidInterpreterRole,
        error.InterpreterRoleMismatch,
        error.InterpreterChanged,
        error.InterpreterArchiveMissing,
        error.InterpreterArchiveMismatch,
        error.InvalidInterpreterInput,
        => h.fail(Eval, .{ .tag = .InvalidModule, .payload = .{ .invalid_module = h.str(@errorName(err)) } }),
        else => h.fail(Eval, .{ .tag = .InitializationFailed, .payload = .{ .initialization_failed = h.str(@errorName(err)) } }),
    };
}

export fn roc_wasm_eval(bundle: h.Bytes, request: h.abi.WasmEvalArg1, role: u8) Eval {
    defer bundle.decref(&h.host);
    defer request.decref(&h.host);
    const full = h.fail(Eval, .{ .tag = .TooManyInvocations, .payload = undefined });
    if (freeSlot() == null) return full;
    const call = start(bundle.items(), request, role) catch |err| return evalFailure(err);
    // Loading an interpreter can yield, so check capacity again before polling.
    const slot = freeSlot() orelse {
        call.deinit();
        return full;
    };
    const step = finish(slot, call, call.poll()) catch |err| return h.fail(Eval, .{
        .tag = switch (err) {
            error.UnexpectedYield => .UnexpectedYield,
            error.ResumeLimit => .ResumeLimit,
        },
        .payload = undefined,
    });
    return h.ok(Eval, step);
}

fn freeSlot() ?*?Suspended {
    for (&suspended) |*slot| if (slot.* == null) return slot;
    return null;
}

export fn roc_wasm_resume(token: u64, reply: h.abi.WasmResumeArg1Result) Resume {
    defer reply.decref(&h.host);
    const slot = find(token) orelse return h.fail(Resume, .invalid_resume);
    const call = slot.*.?.call;
    slot.* = null;
    const ok = reply.tag == .Ok;
    const text = if (ok) reply.payload_ok() else reply.payload_err();
    const step = finish(slot, call, call.resumeWith(text.asSlice(), ok)) catch |err| return h.fail(Resume, switch (err) {
        error.UnexpectedYield => .unexpected_yield,
        error.ResumeLimit => .resume_limit,
    });
    return h.ok(Resume, step);
}

export fn roc_wasm_cancel(token: u64) h.abi.WasmCancelResult {
    const slot = find(token) orelse return .err;
    slot.*.?.call.deinit();
    slot.* = null;
    return .ok;
}

fn find(token: u64) ?*?Suspended {
    for (&suspended) |*slot| {
        const entry = slot.* orelse continue;
        if (entry.token == token) return slot;
    }
    return null;
}

fn finish(slot: *?Suspended, call: *runtime.Invocation, result: anytype) !Step {
    defer if (slot.* == null) call.deinit();
    switch (result catch |err| switch (err) {
        error.UnexpectedYield => return error.UnexpectedYield,
        else => return done(false, @errorName(err)),
    }) {
        .next => |request| {
            if (!std.unicode.utf8ValidateSlice(request)) return done(false, "InvalidUtf8");
            last_token = std.math.add(u64, last_token, 1) catch return error.ResumeLimit;
            slot.* = .{ .token = last_token, .call = call };
            return .{ .tag = .Next, .payload = .{ .next = .{
                .request = h.str(request),
                .@"resume" = last_token,
            } } };
        },
        .done => |outcome| return done(outcome.ok, outcome.bytes),
    }
}

fn done(ok: bool, bytes: []const u8) Step {
    const Done = h.abi.WasmEvalOkDoneResult;
    const value = if (!std.unicode.utf8ValidateSlice(bytes))
        h.fail(Done, h.str("InvalidUtf8"))
    else if (ok)
        h.ok(Done, h.str(bytes))
    else
        h.fail(Done, h.str(bytes));
    return .{ .tag = .Done, .payload = .{ .done = value } };
}
