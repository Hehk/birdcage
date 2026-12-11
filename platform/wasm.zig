const std = @import("std");
const h = @import("common.zig");
const runtime = @import("codemode/wasm.zig");
const Result = h.abi.WasmEvalResult;
const CompileResult = h.abi.WasmCompileResult;

export fn roc_wasm_source_hash(source: h.Str) h.Str {
    defer source.decref(&h.host);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(source.asSlice(), &hash, .{});
    return h.str(&std.fmt.bytesToHex(hash, .lower));
}

export fn roc_wasm_compile(agent: h.abi.RouterOrWorker, source: h.Str) CompileResult {
    defer source.decref(&h.host);
    return compile(agent, source.asSlice()) catch |err| h.fail(CompileResult, h.abi.WasmCompileErr{
        .tag = .CompilerUnavailable,
        .payload = .{ .compiler_unavailable = h.str(@errorName(err)) },
    });
}

fn compile(agent: h.abi.RouterOrWorker, source: []const u8) !CompileResult {
    // Bound the stdin write before spawning; the child checks the body again.
    if (source.len > 16 * 1024) return h.fail(CompileResult, h.abi.WasmCompileErr{
        .tag = .CompilationFailure,
        .payload = .{ .compilation_failure = h.str("SourceTooLarge") },
    });
    const linux = std.os.linux;
    const fd = linux.memfd_create("wasm-compiler-diagnostic", linux.MFD.CLOEXEC);
    if (linux.errno(fd) != .SUCCESS) return error.CompilerDiagnosticUnavailable;
    // Separate file-backed stderr avoids a pipe deadlock on large diagnostics.
    const diagnostic: std.Io.File = .{ .handle = @intCast(fd), .flags = .{ .nonblocking = false } };
    defer diagnostic.close(h.io);

    var child = try std.process.spawn(h.io, .{
        .argv = &.{ "timeout", "--kill-after=2s", "35s", "build/codemode/compile", @tagName(agent) },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .{ .file = diagnostic },
    });
    defer child.kill(h.io);
    try child.stdin.?.writeStreamingAll(h.io, source);
    child.stdin.?.close(h.io);
    child.stdin = null;
    var buffer: [4096]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(h.io, &buffer);
    const bytes = try reader.interface.allocRemaining(h.A, .limited(runtime.max_bundle + 1));
    defer h.A.free(bytes);
    switch (try child.wait(h.io)) {
        .exited => |code| switch (code) {
            0 => {
                if (!std.mem.startsWith(u8, bytes, "\x00asm\x01\x00\x00\x00")) return error.InvalidCompilerOutput;
                const bundle = h.Bytes.allocate(bytes.len, &h.host);
                @memcpy(bundle.elements_ptr.?[0..bytes.len], bytes);
                return h.ok(CompileResult, bundle);
            },
            2 => {
                const len = try diagnostic.readPositionalAll(h.io, &buffer, 0);
                const msg = buffer[0..len];
                const detail = h.str(if (len != 0 and std.unicode.utf8ValidateSlice(msg)) msg else "Roc compilation failed");
                return h.fail(CompileResult, h.abi.WasmCompileErr{
                    .tag = .CompilationFailure,
                    .payload = .{ .compilation_failure = detail },
                });
            },
            else => return error.IsolatedBuildFailed,
        },
        else => return error.IsolatedBuildInterrupted,
    }
}

const Suspended = struct { token: u64, call: *runtime.Invocation };
// Hosted effects run on the orchestration thread and do not yield within Zig.
var suspended: [32]?Suspended = @splat(null);
var last_token: u64 = 0;

export fn roc_wasm_eval(bundle: h.Bytes) Result {
    defer bundle.decref(&h.host);
    for (&suspended) |*slot| {
        if (slot.* != null) continue;
        const call = runtime.Invocation.start(bundle.items(), 1_000_000) catch |err| return failure(err);
        return finish(slot, call, call.poll());
    }
    return failure(error.TooManyInvocations);
}

export fn roc_wasm_resume(token: u64, reply: h.abi.WasmResumeArg1Result) Result {
    defer reply.decref(&h.host);
    const slot = find(token) orelse return failure(error.InvalidResume);
    const call = slot.*.?.call;
    slot.* = null;
    const ok = reply.tag == .Ok;
    const text = if (ok) reply.payload_ok() else reply.payload_err();
    return finish(slot, call, call.resumeWith(text.asSlice(), ok));
}

export fn roc_wasm_cancel(token: u64) h.abi.WasmCancelResult {
    const slot = find(token) orelse return h.fail(h.abi.WasmCancelResult, h.str("InvalidResume"));
    slot.*.?.call.deinit();
    slot.* = null;
    return h.ok(h.abi.WasmCancelResult, .{});
}

fn find(token: u64) ?*?Suspended {
    for (&suspended) |*slot| {
        const entry = slot.* orelse continue;
        if (entry.token == token) return slot;
    }
    return null;
}

fn finish(slot: *?Suspended, call: *runtime.Invocation, result: anyerror!runtime.Step) Result {
    defer if (slot.* == null) call.deinit();
    switch (result catch |err| return failure(err)) {
        .next => |request| {
            if (!std.unicode.utf8ValidateSlice(request)) return failure(error.InvalidUtf8);
            last_token = std.math.add(u64, last_token, 1) catch return failure(error.ResumeLimit);
            slot.* = .{ .token = last_token, .call = call };
            return h.ok(Result, h.abi.DoneOrNext{ .tag = .Next, .payload = .{ .next = .{
                .request = h.str(request),
                .@"resume" = last_token,
            } } });
        },
        .done => |done| {
            if (!std.unicode.utf8ValidateSlice(done.bytes)) return failure(error.InvalidUtf8);
            const Done = h.abi.WasmEvalOkDoneResult;
            const value = if (done.ok) h.ok(Done, h.str(done.bytes)) else h.fail(Done, h.str(done.bytes));
            return h.ok(Result, h.abi.DoneOrNext{ .tag = .Done, .payload = .{ .done = value } });
        },
    }
}

fn failure(err: anyerror) Result {
    const detail = h.str(@errorName(err));
    return switch (err) {
        error.GuestTrapped, error.OutOfFuel, error.CallFailed, error.ResultTooLarge, error.ReplyTooLarge, error.InvalidResult, error.InvalidUtf8 => h.ok(Result, h.abi.DoneOrNext{ .tag = .Done, .payload = .{ .done = h.fail(h.abi.WasmEvalOkDoneResult, detail) } }),
        else => h.fail(Result, detail),
    };
}
