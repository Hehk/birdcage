const std = @import("std");
const c = @import("wasmtime");
const alloc = std.heap.c_allocator;

const max_module_bytes = 1024 * 1024;
const max_memory = 4 * 1024 * 1024;
const max_message_bytes = 16 * 1024;
pub const Step = union(enum) { next: []const u8, done: struct { bytes: []const u8, ok: bool } };

pub const Invocation = struct {
    engine: *c.wasm_engine_t,
    store: *c.wasmtime_store_t,
    entry: c.wasmtime_func_t,
    memory: c.wasmtime_memory_t,
    future: *c.wasmtime_call_future_t = undefined,
    trap: ?*c.wasm_trap_t = null,
    failure: ?*c.wasmtime_error_t = null,
    result: c.wasmtime_val_t = undefined,
    done: bool = false,
    buffer: [max_message_bytes]u8 = undefined,
    pending: ?Pending = null,

    const Pending = struct {
        request_len: usize,
        dst: u32,
        cap: u32,
        result: [*c]c.wasmtime_val_t,
        trap: [*c]?*c.wasm_trap_t,
        reply: ?struct { len: usize, ok: bool } = null,
    };

    pub fn start(bundle: []const u8, namespace: []const u8, name: []const u8, fuel: u64) !*Invocation {
        if (bundle.len > max_module_bytes) return error.BundleTooLarge;
        const config = c.wasm_config_new() orelse return error.EngineInit;
        c.wasmtime_config_consume_fuel_set(config, true);
        c.wasmtime_config_wasm_memory64_set(config, false);
        c.wasmtime_config_wasm_multi_memory_set(config, false);
        c.wasmtime_config_wasm_threads_set(config, false);
        const engine = c.wasm_engine_new_with_config(config) orelse return error.EngineInit;
        errdefer c.wasm_engine_delete(engine);
        var module: ?*c.wasmtime_module_t = null;
        if (failed(c.wasmtime_module_new(engine, bundle.ptr, bundle.len, &module))) return error.InvalidModule;
        defer c.wasmtime_module_delete(module);

        const call = try alloc.create(Invocation);
        errdefer alloc.destroy(call);
        const store = c.wasmtime_store_new(engine, null, null) orelse return error.StoreInit;
        errdefer c.wasmtime_store_delete(store);
        c.wasmtime_store_limiter(store, max_memory, 1024, 1, 1, 1);
        const cx = c.wasmtime_store_context(store);
        if (failed(c.wasmtime_context_set_fuel(cx, fuel))) return error.StoreInit;

        const linker = c.wasmtime_linker_new(engine) orelse return error.LinkerInit;
        defer c.wasmtime_linker_delete(linker);
        var params: [4]?*c.wasm_valtype_t = undefined;
        for (&params) |*p| p.* = c.wasm_valtype_new_i32();
        var returns = [_]?*c.wasm_valtype_t{c.wasm_valtype_new_i32()};
        var param_types: c.wasm_valtype_vec_t = undefined;
        var return_types: c.wasm_valtype_vec_t = undefined;
        c.wasm_valtype_vec_new(&param_types, params.len, &params);
        c.wasm_valtype_vec_new(&return_types, returns.len, &returns);
        const request_type = c.wasm_functype_new(&param_types, &return_types) orelse return error.LinkerInit;
        defer c.wasm_functype_delete(request_type);
        // No host import may access the invocation until the entrypoint starts.
        call.* = .{ .engine = engine, .store = store, .entry = undefined, .memory = undefined, .done = true };
        if (failed(c.wasmtime_linker_define_async_func(linker, namespace.ptr, namespace.len, name.ptr, name.len, request_type, hostRequest, call, null))) return error.LinkerInit;

        var instance: c.wasmtime_instance_t = undefined;
        var trap: ?*c.wasm_trap_t = null;
        var failure: ?*c.wasmtime_error_t = null;
        const init = c.wasmtime_linker_instantiate_async(linker, cx, module, &instance, &trap, &failure) orelse return error.LinkFailed;
        const ready = c.wasmtime_call_future_poll(init);
        c.wasmtime_call_future_delete(init);
        if (!ready or failed(failure)) return error.LinkFailed;
        try checkTrap(trap);
        var entry: c.wasmtime_extern_t = undefined;
        var memory: c.wasmtime_extern_t = undefined;
        if (!c.wasmtime_instance_export_get(cx, &instance, "run", 3, &entry) or entry.kind != c.WASMTIME_EXTERN_FUNC) return error.InvalidEntrypoint;
        if (!c.wasmtime_instance_export_get(cx, &instance, "memory", 6, &memory) or memory.kind != c.WASMTIME_EXTERN_MEMORY) return error.InvalidMemory;
        const entry_type = c.wasmtime_func_type(cx, &entry.of.func) orelse return error.InvalidEntrypoint;
        defer c.wasm_functype_delete(entry_type);
        const results = c.wasm_functype_results(entry_type);
        if (c.wasm_functype_params(entry_type)[0].size != 0 or results[0].size != 1 or
            c.wasm_valtype_kind(results[0].data[0]) != c.WASM_I64) return error.InvalidEntrypoint;

        call.entry = entry.of.func;
        call.memory = memory.of.memory;
        call.future = c.wasmtime_func_call_async(cx, &call.entry, null, 0, &call.result, 1, &call.trap, &call.failure) orelse return error.CallFailed;
        call.done = false;
        return call;
    }

    pub fn deinit(call: *Invocation) void {
        if (!call.done) c.wasmtime_call_future_delete(call.future);
        c.wasmtime_store_delete(call.store);
        c.wasm_engine_delete(call.engine);
        alloc.destroy(call);
    }

    pub fn poll(call: *Invocation) !Step {
        if (!c.wasmtime_call_future_poll(call.future)) {
            const pending = call.pending orelse return error.UnexpectedYield;
            return .{ .next = call.buffer[0..pending.request_len] };
        }
        c.wasmtime_call_future_delete(call.future);
        call.done = true;
        if (failed(call.failure)) return error.CallFailed;
        try checkTrap(call.trap);
        // run packs a guest pointer, 31-bit length, and an Err bit into i64.
        const word: u64 = @bitCast(call.result.of.i64);
        const len: usize = @as(u31, @truncate(word >> 32));
        if (len > max_message_bytes) return error.ResultTooLarge;
        const bytes = span(c.wasmtime_store_context(call.store), &call.memory, @as(u32, @truncate(word)), len) orelse return error.InvalidResult;
        return .{ .done = .{ .bytes = bytes, .ok = word >> 63 == 0 } };
    }

    pub fn resumeWith(call: *Invocation, bytes: []const u8, ok: bool) !Step {
        const pending = &call.pending.?;
        if (bytes.len > pending.cap) return error.ReplyTooLarge;
        @memcpy(call.buffer[0..bytes.len], bytes);
        pending.reply = .{ .len = bytes.len, .ok = ok };
        return call.poll();
    }
};

fn hostRequest(env: ?*anyopaque, caller: ?*c.wasmtime_caller_t, args: [*c]const c.wasmtime_val_t, _: usize, result: [*c]c.wasmtime_val_t, _: usize, trap: [*c]?*c.wasm_trap_t, continuation: [*c]c.wasmtime_async_continuation_t) callconv(.c) void {
    const call: *Invocation = @ptrCast(@alignCast(env.?));
    continuation[0] = .{ .callback = hostReply, .env = env, .finalizer = null };
    if (call.done) return setTrap(trap, "host request before run");
    const src: u32 = @bitCast(args[0].of.i32);
    const len: u32 = @bitCast(args[1].of.i32);
    const dst: u32 = @bitCast(args[2].of.i32);
    const cap: u32 = @bitCast(args[3].of.i32);
    if (len > max_message_bytes or cap > max_message_bytes) return setTrap(trap, "message buffer too large");
    const cx = c.wasmtime_caller_context(caller);
    const request = span(cx, &call.memory, src, len) orelse return setTrap(trap, "invalid request span");
    _ = span(cx, &call.memory, dst, cap) orelse return setTrap(trap, "invalid reply span");
    @memcpy(call.buffer[0..len], request);
    call.pending = .{ .request_len = len, .dst = dst, .cap = cap, .result = result, .trap = trap };
}

fn hostReply(env: ?*anyopaque) callconv(.c) bool {
    const call: *Invocation = @ptrCast(@alignCast(env.?));
    const pending = call.pending orelse return true;
    const reply = pending.reply orelse return false;
    call.pending = null;
    const target = span(c.wasmtime_store_context(call.store), &call.memory, pending.dst, reply.len) orelse {
        setTrap(pending.trap, "invalid reply span");
        return true;
    };
    @memcpy(target, call.buffer[0..reply.len]);
    const len: i32 = @intCast(reply.len);
    pending.result[0] = .{ .kind = c.WASMTIME_I32, .of = .{ .i32 = if (reply.ok) len else ~len } };
    return true;
}

fn span(cx: ?*c.wasmtime_context_t, memory: *const c.wasmtime_memory_t, start: usize, len: usize) ?[]u8 {
    const size = c.wasmtime_memory_data_size(cx, memory);
    if (start > size or len > size - start) return null;
    if (len == 0) return &.{};
    return c.wasmtime_memory_data(cx, memory)[start..][0..len];
}

fn setTrap(out: [*c]?*c.wasm_trap_t, message: []const u8) void {
    out[0] = c.wasmtime_trap_new(message.ptr, message.len);
}

fn failed(err: ?*c.wasmtime_error_t) bool {
    c.wasmtime_error_delete(err orelse return false);
    return true;
}

fn checkTrap(maybe_trap: ?*c.wasm_trap_t) !void {
    const trap = maybe_trap orelse return;
    defer c.wasm_trap_delete(trap);
    var code: c.wasmtime_trap_code_t = undefined;
    if (c.wasmtime_trap_code(trap, &code) and code == c.WASMTIME_TRAP_CODE_OUT_OF_FUEL) return error.OutOfFuel;
    return error.GuestTrapped;
}

test "Roc links a worker guest that requests a tool and resumes" {
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "platform/targets/wasm32");
    try cwd.copyFile("platform/repl/worker/main.roc", tmp.dir, "platform/main.roc", io, .{});
    try cwd.copyFile("platform/repl/worker/Tools.roc", tmp.dir, "platform/Tools.roc", io, .{});
    try cwd.copyFile("build/repl/wasm-host.o", tmp.dir, "platform/targets/wasm32/host.wasm", io, .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "repl.roc", .data =
        \\app [main!] { pf: platform "platform/main.roc" }
        \\import pf.Tools
        \\main! = |_| Tools.read!("probe.txt")
    });

    const roc = try cwd.realPathFileAlloc(io, ".tools/roc/roc", a);
    const build = try std.process.run(a, io, .{
        .argv = &.{ roc, "build", "--jobs=1", "--no-cache", "--opt=dev", "--target=wasm32", "--output=guest.wasm", "repl.roc" },
        .cwd = .{ .dir = tmp.dir },
    });
    if (build.term != .exited or build.term.exited != 0) {
        std.debug.print("Roc build failed:\n{s}{s}", .{ build.stderr, build.stdout });
        return error.GuestBuildFailed;
    }
    const bundle = try tmp.dir.readFileAlloc(io, "guest.wasm", a, .limited(max_module_bytes));
    const call = try Invocation.start(bundle, "birdcage_v1", "call_tool", 1_000_000);
    defer call.deinit();
    const request = switch (try call.poll()) {
        .next => |bytes| bytes,
        .done => return error.ExpectedToolRequest,
    };
    const req = try std.json.parseFromSliceLeaky(struct { v: u8, tool: []const u8, path: []const u8 }, a, request, .{});
    try std.testing.expectEqual(@as(u8, 1), req.v);
    try std.testing.expectEqualStrings("read", req.tool);
    try std.testing.expectEqualStrings("probe.txt", req.path);
    switch (try call.resumeWith("stub reply", true)) {
        .done => |result| {
            try std.testing.expect(result.ok);
            try std.testing.expectEqualStrings("stub reply", result.bytes);
        },
        .next => return error.UnexpectedToolRequest,
    }
}

test "in-process execution still rejects bad spans, infinite loops and WASI" {
    const prefix =
        \\(module
        \\  (import "host" "request" (func $request (param i32 i32 i32 i32) (result i32)))
        \\  (memory (export "memory") 1)
        \\  (func (export "run") (result i64)
    ;
    const cases = .{
        .{ error.CallFailed, prefix ++ "(drop (call $request (i32.const 0) (i32.const 9) (i32.const -1) (i32.const 16))) (i64.const 0)))" },
        .{ error.OutOfFuel, prefix ++ "(loop $forever (br $forever)) (i64.const 0)))" },
        .{ error.LinkFailed, "(module (import \"wasi_snapshot_preview1\" \"proc_exit\" (func (param i32))))" },
        .{ error.LinkFailed, "(module (memory (export \"memory\") 65))" },
    };
    inline for (cases) |case| try std.testing.expectError(case[0], pollWat(case[1]));
}

fn pollWat(wat: []const u8) !void {
    var bytes: c.wasm_byte_vec_t = undefined;
    if (failed(c.wasmtime_wat2wasm(wat.ptr, wat.len, &bytes))) return error.InvalidFixture;
    defer c.wasm_byte_vec_delete(&bytes);
    const call = try Invocation.start(bytes.data[0..bytes.size], "host", "request", 10000);
    defer call.deinit();
    _ = try call.poll();
}
