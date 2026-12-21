const std = @import("std");
const abi = @import("abi");

var env: abi.RocEnv = .{ .allocator = std.heap.c_allocator, .roc_io = abi.RocIo.default() };
var host = abi.makeRocHost(&env);

const Bytes = extern struct {
    data: ?[*]const u8 = null,
    len: usize = 0,

    fn slice(self: Bytes) []const u8 {
        return if (self.data) |ptr| ptr[0..self.len] else "";
    }

    fn str(self: Bytes) abi.RocStr {
        return abi.RocStr.fromSlice(self.slice(), &host);
    }
};

fn owned(text: abi.RocStr) Bytes {
    defer text.decref(&host);
    const bytes = text.asSlice();
    if (bytes.len == 0) return .{};
    const copy = std.heap.c_allocator.dupe(u8, bytes) catch return .{};
    return .{ .data = copy.ptr, .len = copy.len };
}

export fn bc_events_path(after: i64) Bytes {
    return owned(abi.roc_events_path(after));
}

export fn bc_message_body(message: Bytes, session: Bytes, client_message_id: Bytes) Bytes {
    return owned(abi.roc_message_body(message.str(), session.str(), client_message_id.str()));
}

export fn bc_page(after: i64, json: Bytes) Bytes {
    if (!std.unicode.utf8ValidateSlice(json.slice())) return .{};
    return owned(abi.roc_page(after, json.str()));
}

export fn bc_free(bytes: Bytes) void {
    if (bytes.data) |ptr| std.heap.c_allocator.free(ptr[0..bytes.len]);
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
export fn roc_dbg(bytes: [*]const u8, len: usize) void {
    host.roc_dbg(&host, bytes, len);
}
export fn roc_expect_failed(bytes: [*]const u8, len: usize) void {
    host.roc_expect_failed(&host, bytes, len);
}
export fn roc_crashed(bytes: [*]const u8, len: usize) noreturn {
    host.roc_crashed(&host, bytes, len);
    unreachable;
}
