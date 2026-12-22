const std = @import("std");
const abi = @import("abi");

const allocator = std.heap.wasm_allocator;
var env: abi.RocEnv = .{ .allocator = allocator, .roc_io = abi.RocIo.freestanding() };
var host = abi.makeRocHost(&env);

export fn alloc(len: usize) [*]u8 {
    return (allocator.alloc(u8, len) catch @trap()).ptr;
}

fn rocStr(ptr: [*]const u8, len: usize) abi.RocStr {
    return abi.RocStr.fromSlice(ptr[0..len], &host);
}

fn result(text: abi.RocStr) u64 {
    defer text.decref(&host);
    const bytes = text.asSlice();
    if (bytes.len == 0) return 0;
    const copy = alloc(bytes.len);
    @memcpy(copy[0..bytes.len], bytes);
    return (@as(u64, bytes.len) << 32) | @intFromPtr(copy);
}

export fn events_path(after: i64) u64 {
    return result(abi.roc_events_path(after));
}

export fn message_body(message: [*]const u8, message_len: usize, session: [*]const u8, session_len: usize, id: [*]const u8, id_len: usize) u64 {
    return result(abi.roc_message_body(rocStr(message, message_len), rocStr(session, session_len), rocStr(id, id_len)));
}

export fn page(after: i64, json: [*]const u8, len: usize) u64 {
    if (!std.unicode.utf8ValidateSlice(json[0..len])) return 0;
    return result(abi.roc_page(after, rocStr(json, len)));
}

export fn roc_alloc(len: usize, alignment: usize) *anyopaque {
    return host.roc_alloc(&host, len, alignment);
}
export fn roc_realloc(ptr: *anyopaque, len: usize, alignment: usize) *anyopaque {
    return host.roc_realloc(&host, ptr, len, alignment);
}
export fn roc_dealloc(ptr: *anyopaque, alignment: usize) void {
    host.roc_dealloc(&host, ptr, alignment);
}
export fn roc_dbg(_: [*]const u8, _: usize) void {}
export fn roc_expect_failed(_: [*]const u8, _: usize) void {
    @trap();
}
export fn roc_crashed(_: [*]const u8, _: usize) noreturn {
    @trap();
}
