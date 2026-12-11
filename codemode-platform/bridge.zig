const std = @import("std");
const abi = @import("abi");

const max_bytes = 16 * 1024;
var heap: [128 * 1024]u8 = undefined;
var arena = std.heap.FixedBufferAllocator.init(&heap);
var env: abi.RocEnv = .{ .allocator = undefined, .roc_io = abi.RocIo.freestanding() };
var host = abi.makeRocHost(&env);
var output: [max_bytes]u8 = undefined;

extern "birdcage_v1" fn call_tool(src: [*]const u8, len: usize, dst: [*]u8, cap: usize) i32;

const Result = abi.RunResult;
const version: u8 = 1;

export fn bc_read(path: abi.RocStr) Result {
    defer path.decref(&host);
    return request(.{ .v = version, .tool = "read", .path = path.asSlice() });
}

export fn bc_write(path: abi.RocStr, content: abi.RocStr) Result {
    defer path.decref(&host);
    defer content.decref(&host);
    return request(.{ .v = version, .tool = "write", .path = path.asSlice(), .content = content.asSlice() });
}

export fn bc_edit(path: abi.RocStr, old: abi.RocStr, new: abi.RocStr) Result {
    defer path.decref(&host);
    defer old.decref(&host);
    defer new.decref(&host);
    return request(.{ .v = version, .tool = "edit", .path = path.asSlice(), .oldText = old.asSlice(), .newText = new.asSlice() });
}

export fn bc_bash(command: abi.RocStr) Result {
    defer command.decref(&host);
    return request(.{ .v = version, .tool = "bash", .command = command.asSlice() });
}

export fn bc_send_summary(text: abi.RocStr) Result {
    defer text.decref(&host);
    return request(.{ .v = version, .tool = "send_summary", .text = text.asSlice() });
}

export fn bc_sessions_list() Result {
    return request(.{ .v = version, .tool = "sessions_list" });
}

export fn bc_sessions_read(id: abi.RocStr, offset: u32, count: u32) Result {
    defer id.decref(&host);
    return request(.{ .v = version, .tool = "sessions_read", .session_id = id.asSlice(), .offset = offset, .count = count });
}

export fn bc_sessions_search(query: abi.RocStr) Result {
    defer query.decref(&host);
    return request(.{ .v = version, .tool = "sessions_search", .query = query.asSlice() });
}

export fn bc_create_session(text: abi.RocStr) Result {
    defer text.decref(&host);
    return request(.{ .v = version, .tool = "create_session", .text = text.asSlice() });
}

export fn bc_send_to_session(id: abi.RocStr, text: abi.RocStr) Result {
    defer id.decref(&host);
    defer text.decref(&host);
    return request(.{ .v = version, .tool = "send_to_session", .session_id = id.asSlice(), .text = text.asSlice() });
}

export fn bc_correct_session(id: abi.RocStr, turn: abi.RocStr, text: abi.RocStr) Result {
    defer id.decref(&host);
    defer turn.decref(&host);
    defer text.decref(&host);
    return request(.{ .v = version, .tool = "correct_session", .session_id = id.asSlice(), .turn_id = turn.asSlice(), .text = text.asSlice() });
}

fn request(args: anytype) Result {
    var buffer: [max_bytes]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    std.json.Stringify.value(args, .{}, &writer) catch
        return toolResult(false, "Tool request too large");
    return send(writer.buffered());
}

fn send(bytes: []const u8) Result {
    var reply: [max_bytes]u8 = undefined;
    const count = call_tool(bytes.ptr, bytes.len, &reply, reply.len);
    const ok = count >= 0;
    const len: usize = @intCast(if (ok) count else ~count);
    if (len > reply.len) @trap();
    return toolResult(ok, reply[0..len]);
}

fn toolResult(ok: bool, bytes: []const u8) Result {
    const text = abi.RocStr.fromSlice(bytes, &host);
    return .{ .payload = std.mem.asBytes(&text).*, .tag = if (ok) .Ok else .Err };
}

export fn run() u64 {
    env.allocator = arena.allocator();
    const result = abi.roc_script();
    defer result.decref(&host);
    const ok = result.tag == .Ok;
    const text = if (ok) result.payload_ok() else result.payload_err();
    const bytes = text.asSlice();
    if (bytes.len > output.len) @trap();
    // The result's Roc storage can be released before Wasmtime copies the bytes.
    @memcpy(output[0..bytes.len], bytes);
    return (@as(u64, @intFromBool(!ok)) << 63) | (@as(u64, bytes.len) << 32) | @intFromPtr(&output);
}

export fn roc_alloc(n: usize, alignment: usize) *anyopaque {
    return host.roc_alloc(&host, n, alignment);
}
export fn roc_dealloc(ptr: *anyopaque, alignment: usize) void {
    host.roc_dealloc(&host, ptr, alignment);
}
export fn roc_realloc(ptr: *anyopaque, n: usize, alignment: usize) *anyopaque {
    return host.roc_realloc(&host, ptr, n, alignment);
}
export fn roc_crashed(_: [*]const u8, _: usize) noreturn {
    @trap();
}
export fn roc_dbg(_: [*]const u8, _: usize) void {}
export fn roc_expect_failed(_: [*]const u8, _: usize) void {
    @trap();
}
