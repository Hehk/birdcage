const std = @import("std");
const c = @import("wasmtime");
const alloc = std.heap.c_allocator;

const max_module_bytes = 1024 * 1024;
const max_memory = 4 * 1024 * 1024;
pub const max_interpreter_bytes = 64 * 1024 * 1024;
const interpreter_memory = 256 * 1024 * 1024;
// The embedded compiler uses roughly 350M fuel for short tool calls.
pub const interpreter_fuel = 2_000_000_000;
const max_message_bytes = 16 * 1024;
// repl_programs.bundle holds either a Wasm module or magic/version/role/SHA-256/source.
const recipe_magic = "BCRI";
const recipe_version = 1;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Digest = [Sha256.digest_length]u8;
const recipe_header_len = recipe_magic.len + 2 + Sha256.digest_length;
pub const max_recipe_bytes = recipe_header_len + max_message_bytes;
pub const Role = enum(u8) { worker = 0, router = 1 };
pub const Step = union(enum) { next: []const u8, done: struct { bytes: []const u8, ok: bool } };

pub fn isRecipe(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, recipe_magic);
}

pub const Interpreter = struct {
    engine: *c.wasm_engine_t,
    module: *c.wasmtime_module_t,
    digest: Digest,

    pub fn init(bytes: []const u8) !Interpreter {
        if (bytes.len > max_interpreter_bytes) return error.BundleTooLarge;
        return initHashed(bytes, hash(bytes));
    }

    fn initHashed(bytes: []const u8, digest: Digest) !Interpreter {
        const engine = try newEngine();
        errdefer c.wasm_engine_delete(engine);
        const module = try compile(engine, bytes);
        return .{ .engine = engine, .module = module, .digest = digest };
    }

    pub fn deinit(self: Interpreter) void {
        c.wasmtime_module_delete(self.module);
        c.wasm_engine_delete(self.engine);
    }

    pub fn recipe(self: Interpreter, out: *[max_recipe_bytes]u8, role: Role, source: []const u8) ![]const u8 {
        try validateSource(source);
        @memcpy(out[0..recipe_magic.len], recipe_magic);
        out[recipe_magic.len] = recipe_version;
        out[recipe_magic.len + 1] = @backingInt(role);
        @memcpy(out[recipe_magic.len + 2 .. recipe_header_len], &self.digest);
        @memcpy(out[recipe_header_len..][0..source.len], source);
        return out[0 .. recipe_header_len + source.len];
    }

    pub fn start(self: Interpreter, saved: []const u8, role: Role, fuel: u64) !*Invocation {
        return self.startRecipe(try parseRecipe(saved, role), fuel);
    }

    fn startRecipe(self: Interpreter, saved: Recipe, fuel: u64) !*Invocation {
        if (!std.mem.eql(u8, &saved.digest, &self.digest)) return error.InterpreterChanged;
        return Invocation.instantiate(self.engine, self.module, "birdcage_v1", "call_tool", fuel, interpreter_memory, .{ .role = saved.role, .source = saved.source });
    }
};

pub const InterpreterCache = struct {
    lock: std.Io.Mutex = .init,
    loaded: ?struct { interpreter: Interpreter, stat: std.Io.File.Stat } = null,

    // Single-caller profiling API. The borrowed interpreter is valid until the cache is updated.
    pub fn get(self: *InterpreterCache, io: std.Io, dir: std.Io.Dir, path: []const u8) !Interpreter {
        try self.lock.lock(io);
        defer self.lock.unlock(io);
        return self.loadDefault(io, dir, path, null);
    }

    pub fn prepare(self: *InterpreterCache, io: std.Io, dir: std.Io.Dir, path: []const u8, out: *[max_recipe_bytes]u8, role: Role, source: []const u8) ![]const u8 {
        try self.lock.lock(io);
        defer self.lock.unlock(io);
        return (try self.loadDefault(io, dir, path, null)).recipe(out, role, source);
    }

    pub fn start(self: *InterpreterCache, io: std.Io, dir: std.Io.Dir, path: []const u8, bytes: []const u8, role: Role) !*Invocation {
        const saved = try parseRecipe(bytes, role);
        try self.lock.lock(io);
        defer self.lock.unlock(io);
        const current = self.loadDefault(io, dir, path, saved.digest) catch |err| switch (err) {
            error.FileNotFound, error.InterpreterChanged, error.InvalidInterpreterFile => {
                const old = try loadArchive(io, dir, saved.digest);
                // The instantiated store retains the engine and module after we release our handles.
                defer old.deinit();
                return old.startRecipe(saved, interpreter_fuel);
            },
            else => return err,
        };
        return current.startRecipe(saved, interpreter_fuel);
    }

    fn loadDefault(self: *InterpreterCache, io: std.Io, dir: std.Io.Dir, path: []const u8, expected: ?Digest) !Interpreter {
        const file = try dir.openFile(io, path, .{});
        defer file.close(io);
        const stat = try file.stat(io);
        if (self.loaded) |loaded| {
            if (sameFile(loaded.stat, stat)) {
                try requireDigest(expected, loaded.interpreter.digest);
                return loaded.interpreter;
            }
        }
        const bytes = try readArtifact(io, file, stat);
        defer alloc.free(bytes);
        const digest = hash(bytes);
        try requireDigest(expected, digest);
        if (self.loaded) |*loaded| {
            if (std.mem.eql(u8, &loaded.interpreter.digest, &digest)) {
                loaded.stat = stat;
                return loaded.interpreter;
            }
        }
        const interpreter = try Interpreter.initHashed(bytes, digest);
        self.deinit();
        self.loaded = .{ .interpreter = interpreter, .stat = stat };
        return interpreter;
    }

    pub fn deinit(self: *InterpreterCache) void {
        if (self.loaded) |loaded| loaded.interpreter.deinit();
        self.loaded = null;
    }
};

const Recipe = struct { digest: Digest, role: Role, source: []const u8 };

fn parseRecipe(saved: []const u8, role: Role) !Recipe {
    if (!isRecipe(saved) or saved.len < recipe_header_len or saved[recipe_magic.len] != recipe_version)
        return error.InvalidInterpreterRecipe;
    if (saved[recipe_magic.len + 1] != @backingInt(role)) return error.InterpreterRoleMismatch;
    const source = saved[recipe_header_len..];
    try validateSource(source);
    return .{ .digest = saved[recipe_magic.len + 2 .. recipe_header_len].*, .role = role, .source = source };
}

fn hash(bytes: []const u8) Digest {
    var digest: Digest = undefined;
    Sha256.hash(bytes, &digest, .{});
    return digest;
}

fn requireDigest(expected: ?Digest, actual: Digest) !void {
    if (expected) |want| if (!std.mem.eql(u8, &want, &actual)) return error.InterpreterChanged;
}

fn sameFile(a: std.Io.File.Stat, b: std.Io.File.Stat) bool {
    return a.inode == b.inode and a.size == b.size and a.mtime.nanoseconds == b.mtime.nanoseconds and a.ctime.nanoseconds == b.ctime.nanoseconds;
}

fn readArtifact(io: std.Io, file: std.Io.File, stat: std.Io.File.Stat) ![]u8 {
    if (stat.kind != .file or stat.size > max_interpreter_bytes) return error.InvalidInterpreterFile;
    const bytes = try alloc.alloc(u8, @intCast(stat.size));
    errdefer alloc.free(bytes);
    if (try file.readPositionalAll(io, bytes, 0) != bytes.len or !sameFile(stat, try file.stat(io))) return error.InterpreterChanged;
    return bytes;
}

fn loadArchive(io: std.Io, dir: std.Io.Dir, expected: Digest) !Interpreter {
    const path = ".tools/roc-interpreters/" ++ std.fmt.bytesToHex(expected, .lower) ++ ".wasm";
    const file = dir.openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return error.InterpreterArchiveMissing,
        else => return err,
    };
    defer file.close(io);
    const bytes = try readArtifact(io, file, try file.stat(io));
    defer alloc.free(bytes);
    const digest = hash(bytes);
    if (!std.mem.eql(u8, &expected, &digest)) return error.InterpreterArchiveMismatch;
    return Interpreter.initHashed(bytes, digest);
}

fn validateSource(source: []const u8) !void {
    if (source.len == 0 or source.len > max_message_bytes or !std.unicode.utf8ValidateSlice(source)) return error.InvalidInterpreterSource;
}

fn newEngine() !*c.wasm_engine_t {
    const config = c.wasm_config_new() orelse return error.EngineInit;
    c.wasmtime_config_consume_fuel_set(config, true);
    c.wasmtime_config_wasm_memory64_set(config, false);
    c.wasmtime_config_wasm_multi_memory_set(config, false);
    c.wasmtime_config_wasm_threads_set(config, false);
    return c.wasm_engine_new_with_config(config) orelse error.EngineInit;
}

fn compile(engine: *c.wasm_engine_t, bytes: []const u8) !*c.wasmtime_module_t {
    var module: ?*c.wasmtime_module_t = null;
    if (failed(c.wasmtime_module_new(engine, bytes.ptr, bytes.len, &module))) return error.InvalidModule;
    return module orelse error.InvalidModule;
}

pub const Invocation = struct {
    owned_engine: ?*c.wasm_engine_t = null,
    store: *c.wasmtime_store_t,
    entry: c.wasmtime_func_t,
    memory: c.wasmtime_memory_t,
    future: *c.wasmtime_call_future_t = undefined,
    trap: ?*c.wasm_trap_t = null,
    failure: ?*c.wasmtime_error_t = null,
    result: c.wasmtime_val_t = undefined,
    args: [2]c.wasmtime_val_t = undefined,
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
        const engine = try newEngine();
        errdefer c.wasm_engine_delete(engine);
        const module = try compile(engine, bundle);
        defer c.wasmtime_module_delete(module);
        const call = try instantiate(engine, module, namespace, name, fuel, max_memory, null);
        call.owned_engine = engine;
        return call;
    }

    const Input = struct { role: Role, source: []const u8 };

    fn instantiate(engine: *c.wasm_engine_t, module: *c.wasmtime_module_t, namespace: []const u8, name: []const u8, fuel: u64, memory_limit: i64, input: ?Input) !*Invocation {
        const call = try alloc.create(Invocation);
        errdefer alloc.destroy(call);
        const store = c.wasmtime_store_new(engine, null, null) orelse return error.StoreInit;
        errdefer c.wasmtime_store_delete(store);
        c.wasmtime_store_limiter(store, memory_limit, 1024, 1, 1, 1);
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
        call.* = .{ .store = store, .entry = undefined, .memory = undefined, .done = true };
        if (failed(c.wasmtime_linker_define_async_func(linker, namespace.ptr, namespace.len, name.ptr, name.len, request_type, hostRequest, call, null))) return error.LinkerInit;

        var instance: c.wasmtime_instance_t = undefined;
        var trap: ?*c.wasm_trap_t = null;
        var failure: ?*c.wasmtime_error_t = null;
        const init = c.wasmtime_linker_instantiate_async(linker, cx, module, &instance, &trap, &failure) orelse return error.LinkFailed;
        const ready = c.wasmtime_call_future_poll(init);
        c.wasmtime_call_future_delete(init);
        const link_failed = failed(failure);
        try checkTrap(trap);
        if (!ready or link_failed) return error.LinkFailed;
        var memory: c.wasmtime_extern_t = undefined;
        if (!c.wasmtime_instance_export_get(cx, &instance, "memory", 6, &memory) or memory.kind != c.WASMTIME_EXTERN_MEMORY) return error.InvalidMemory;
        call.memory = memory.of.memory;
        call.entry = try entrypoint(cx, &instance, "run", if (input != null) &.{ c.WASM_I32, c.WASM_I32 } else &.{}, c.WASM_I64);
        if (input) |value| {
            const ptr = try entrypoint(cx, &instance, "input_ptr", &.{}, c.WASM_I32);
            var result: c.wasmtime_val_t = undefined;
            trap = null;
            failure = null;
            const get_ptr = c.wasmtime_func_call_async(cx, &ptr, null, 0, &result, 1, &trap, &failure) orelse return error.CallFailed;
            const ptr_ready = c.wasmtime_call_future_poll(get_ptr);
            c.wasmtime_call_future_delete(get_ptr);
            const ptr_failed = failed(failure);
            try checkTrap(trap);
            if (!ptr_ready or ptr_failed) return error.CallFailed;
            const target = span(cx, &call.memory, @as(u32, @bitCast(result.of.i32)), value.source.len) orelse return error.InvalidInterpreterInput;
            @memcpy(target, value.source);
            call.args = .{ i32Value(@backingInt(value.role)), i32Value(@intCast(value.source.len)) };
        }
        call.future = c.wasmtime_func_call_async(cx, &call.entry, &call.args, if (input != null) 2 else 0, &call.result, 1, &call.trap, &call.failure) orelse return error.CallFailed;
        call.done = false;
        return call;
    }

    pub fn deinit(call: *Invocation) void {
        if (!call.done) c.wasmtime_call_future_delete(call.future);
        c.wasmtime_store_delete(call.store);
        if (call.owned_engine) |engine| c.wasm_engine_delete(engine);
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

    pub fn remainingFuel(call: *const Invocation) !u64 {
        if (!call.done) return error.InvocationActive;
        var fuel: u64 = undefined;
        if (failed(c.wasmtime_context_get_fuel(c.wasmtime_store_context(call.store), &fuel))) return error.FuelUnavailable;
        return fuel;
    }

    pub fn resumeWith(call: *Invocation, bytes: []const u8, ok: bool) !Step {
        const pending = &call.pending.?;
        if (bytes.len > pending.cap) return error.ReplyTooLarge;
        @memcpy(call.buffer[0..bytes.len], bytes);
        pending.reply = .{ .len = bytes.len, .ok = ok };
        return call.poll();
    }
};

fn entrypoint(cx: ?*c.wasmtime_context_t, instance: *const c.wasmtime_instance_t, name: []const u8, params: []const c.wasm_valkind_t, result: c.wasm_valkind_t) !c.wasmtime_func_t {
    var entry: c.wasmtime_extern_t = undefined;
    if (!c.wasmtime_instance_export_get(cx, instance, name.ptr, name.len, &entry) or entry.kind != c.WASMTIME_EXTERN_FUNC) return error.InvalidEntrypoint;
    const entry_type = c.wasmtime_func_type(cx, &entry.of.func) orelse return error.InvalidEntrypoint;
    defer c.wasm_functype_delete(entry_type);
    const inputs = c.wasm_functype_params(entry_type)[0];
    const results = c.wasm_functype_results(entry_type)[0];
    if (inputs.size != params.len or results.size != 1 or c.wasm_valtype_kind(results.data[0]) != result) return error.InvalidEntrypoint;
    for (params, 0..) |kind, i| if (c.wasm_valtype_kind(inputs.data[i]) != kind) return error.InvalidEntrypoint;
    return entry.of.func;
}

fn i32Value(value: i32) c.wasmtime_val_t {
    return .{ .kind = c.WASMTIME_I32, .of = .{ .i32 = value } };
}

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

fn watBytes(wat: []const u8) !c.wasm_byte_vec_t {
    var bytes: c.wasm_byte_vec_t = undefined;
    if (failed(c.wasmtime_wat2wasm(wat.ptr, wat.len, &bytes))) return error.InvalidFixture;
    return bytes;
}

fn pollWat(wat: []const u8) !void {
    var bytes = try watBytes(wat);
    defer c.wasm_byte_vec_delete(&bytes);
    const call = try Invocation.start(bytes.data[0..bytes.size], "host", "request", 10000);
    defer call.deinit();
    _ = try call.poll();
}

test "interpreter rejects oversized memory and out of bounds input" {
    const cases = .{
        .{ error.LinkFailed, "(memory (export \"memory\") 4097) (func (export \"input_ptr\") (result i32) i32.const 0)" },
        .{ error.InvalidInterpreterInput, "(memory (export \"memory\") 1) (func (export \"input_ptr\") (result i32) i32.const 65536)" },
        .{ error.InvalidEntrypoint, "(memory (export \"memory\") 1) (func (export \"input_ptr\") (result i64) i64.const 0)" },
    };
    inline for (cases) |case| {
        var bytes = try watBytes("(module " ++ case[1] ++ " (func (export \"run\") (param i32 i32) (result i64) i64.const 0))");
        defer c.wasm_byte_vec_delete(&bytes);
        const i = try Interpreter.init(bytes.data[0..bytes.size]);
        defer i.deinit();
        var buffer: [max_recipe_bytes]u8 = undefined;
        try std.testing.expectError(error.InvalidInterpreterSource, i.recipe(&buffer, .worker, &(@as([max_message_bytes + 1]u8, @splat('x')))));
        const recipe = try i.recipe(&buffer, .worker, "Ok(\"\")");
        try std.testing.expectError(case[0], i.start(recipe, .worker, 10_000));
    }
}

test "replacing the cached default leaves a suspended invocation usable" {
    const testing = std.testing;
    const wat =
        \\(module
        \\  (import "birdcage_v1" "call_tool" (func $call (param i32 i32 i32 i32) (result i32)))
        \\  (memory (export "memory") 1)
        \\  (func (export "input_ptr") (result i32) i32.const 0)
        \\  (func (export "run") (param i32 i32) (result i64)
        \\    (drop (call $call (i32.const 0) (local.get 1) (i32.const 16) (i32.const 16)))
        \\    (i64.const 8589934608)))
    ;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var bytes = try watBytes(wat);
    defer c.wasm_byte_vec_delete(&bytes);
    const wasm = bytes.data[0..bytes.size];
    const path = "interpreter.wasm";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = wasm });
    var cache: InterpreterCache = .{};
    defer cache.deinit();
    var first: [max_recipe_bytes]u8 = undefined;
    const saved = try cache.prepare(testing.io, tmp.dir, path, &first, .worker, "x");
    const call = try cache.start(testing.io, tmp.dir, path, saved, .worker);
    defer call.deinit();
    try testing.expectEqualStrings("x", (try call.poll()).next);

    const changed = try std.mem.concat(testing.allocator, u8, &.{ wasm, "\x00\x02\x01x" });
    defer testing.allocator.free(changed);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = changed });
    var second: [max_recipe_bytes]u8 = undefined;
    const replacement = try cache.prepare(testing.io, tmp.dir, path, &second, .worker, "x");
    try testing.expect(!std.mem.eql(u8, saved, replacement));
    const step = try call.resumeWith("ok", true);
    try testing.expect(step.done.ok);
    try testing.expectEqualStrings("ok", step.done.bytes);
}
