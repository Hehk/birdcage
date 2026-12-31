const std = @import("std");
const builtins = @import("builtins");
const layout = @import("layout");
const Interpreter = @import("eval").LirInterpreter;
const RocStr = builtins.str.RocStr;
const RocOps = builtins.host_abi.RocOps;

extern "birdcage_v1" fn call_tool(src: [*]const u8, len: usize, dst: [*]u8, cap: usize) i32;

// Try(Str, Str) at the pinned Roc wasm32 ABI, shared by tools and roc_script.
pub const Result = extern struct {
    text: RocStr,
    tag: enum(u8) { err, ok },
};

pub fn isResult(layouts: *const layout.Store, index: layout.Idx) bool {
    const repr = layouts.getLayout(index);
    if (repr.tag != .tag_union) return false;
    const info = layouts.getTagUnionInfo(repr);
    return info.variants.len == 2 and info.size() == @sizeOf(Result) and
        info.discriminant_offset == @offsetOf(Result, "tag") and
        info.data.discriminant_size == 1;
}

const Tool = enum {
    bc_bash,
    bc_edit,
    bc_read,
    bc_send_summary,
    bc_write,
    bc_create_session,
    bc_send_to_session,
    bc_sessions_list,
    bc_sessions_read,
    bc_sessions_search,
};

pub fn dispatch(ctx: *anyopaque, call: Interpreter.HostedCall) Interpreter.Error!void {
    const ops: *RocOps = @ptrCast(@alignCast(ctx));
    const tool = std.meta.stringToEnum(Tool, call.symbol) orelse return error.UnsupportedHostedFunction;
    if (!isResult(call.layouts, call.ret_layout)) return error.InvalidHostedFunctionSignature;
    const count: usize = switch (tool) {
        .bc_sessions_list => 0,
        .bc_edit => 3,
        .bc_write, .bc_send_to_session, .bc_sessions_read => 2,
        else => 1,
    };
    if (count == 0) {
        for (call.arg_layouts) |index| {
            if (call.layouts.layoutSize(call.layouts.getLayout(index)) != 0) return error.InvalidHostedFunctionSignature;
        }
    } else {
        if (call.arg_offsets.len != count) return error.InvalidHostedFunctionSignature;
        for (call.arg_layouts) |index| {
            const repr = call.layouts.getLayout(index);
            if (repr.tag != .scalar or repr.getScalar().tag != .str) return error.InvalidHostedFunctionSignature;
        }
    }

    var argv: [3]RocStr = undefined;
    var s: [3][]const u8 = undefined;
    for (call.arg_offsets[0..count], 0..) |offset, i| {
        argv[i] = @as(*const RocStr, @ptrCast(@alignCast(call.args.ptr + offset))).*;
        s[i] = argv[i].asSlice();
    }
    defer for (argv[0..count]) |*arg| arg.decref(ops);

    const v: u8 = 1;
    const name = @tagName(tool)[3..];
    const result = switch (tool) {
        .bc_bash => request(ops, .{ .v = v, .tool = name, .command = s[0] }),
        .bc_edit => request(ops, .{ .v = v, .tool = name, .path = s[0], .oldText = s[1], .newText = s[2] }),
        .bc_read => request(ops, .{ .v = v, .tool = name, .path = s[0] }),
        .bc_send_summary, .bc_create_session => request(ops, .{ .v = v, .tool = name, .text = s[0] }),
        .bc_write => request(ops, .{ .v = v, .tool = name, .path = s[0], .content = s[1] }),
        .bc_send_to_session => request(ops, .{ .v = v, .tool = name, .session_id = s[0], .text = s[1] }),
        .bc_sessions_list => request(ops, .{ .v = v, .tool = name }),
        .bc_sessions_read => request(ops, .{ .v = v, .tool = name, .session_id = s[0], .cursor = s[1] }),
        .bc_sessions_search => request(ops, .{ .v = v, .tool = name, .query = s[0] }),
    };
    const ret: *Result = @ptrCast(@alignCast(call.ret.ptr));
    ret.* = result;
}

fn request(ops: *RocOps, args: anytype) Result {
    var buffer: [16 * 1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    std.json.Stringify.value(args, .{}, &writer) catch return resultText(ops, false, "Tool request too large");
    const bytes = writer.buffered();
    var reply: [16 * 1024]u8 = undefined;
    const count = call_tool(bytes.ptr, bytes.len, &reply, reply.len);
    const ok = count >= 0;
    const len: usize = @intCast(if (ok) count else ~count);
    if (len > reply.len or !std.unicode.utf8ValidateSlice(reply[0..len])) return resultText(ops, false, "Invalid tool reply");
    return resultText(ops, ok, reply[0..len]);
}

fn resultText(ops: *RocOps, ok: bool, bytes: []const u8) Result {
    return .{ .text = RocStr.fromSlice(bytes, ops), .tag = if (ok) .ok else .err };
}

pub const Host = struct {
    allocator: std.mem.Allocator,
    expect_failed: bool = false,

    pub fn rocOps(self: *Host) RocOps {
        return .{
            .env = self,
            .roc_alloc = alloc,
            .roc_dealloc = dealloc,
            .roc_realloc = realloc,
            .roc_dbg = dbg,
            .roc_expect_failed = expectFailed,
            .roc_crashed = crash,
            .hosted_fns = builtins.host_abi.emptyHostedFunctions(),
        };
    }

    fn fromOps(ops: *RocOps) *Host {
        return @ptrCast(@alignCast(ops.env));
    }

    fn prefix(alignment: usize) usize {
        return @max(alignment, @sizeOf(usize));
    }

    fn alloc(ops: *RocOps, len: usize, alignment: usize) callconv(.c) *anyopaque {
        const head = prefix(alignment);
        const raw = fromOps(ops).allocator.rawAlloc(head + len, .fromByteUnits(head), @returnAddress()) orelse @trap();
        @as(*usize, @ptrCast(@alignCast(raw))).* = len;
        return raw + head;
    }

    fn block(ptr: *anyopaque, head: usize) []u8 {
        const raw = @as([*]u8, @ptrCast(ptr)) - head;
        const len = @as(*const usize, @ptrCast(@alignCast(raw))).*;
        return raw[0 .. head + len];
    }

    fn dealloc(ops: *RocOps, ptr: *anyopaque, alignment: usize) callconv(.c) void {
        const head = prefix(alignment);
        fromOps(ops).allocator.rawFree(block(ptr, head), .fromByteUnits(head), @returnAddress());
    }

    fn realloc(ops: *RocOps, ptr: *anyopaque, len: usize, alignment: usize) callconv(.c) *anyopaque {
        const head = prefix(alignment);
        const old = block(ptr, head)[head..];
        const new = alloc(ops, len, alignment);
        const n = @min(old.len, len);
        @memcpy(@as([*]u8, @ptrCast(new))[0..n], old[0..n]);
        dealloc(ops, ptr, alignment);
        return new;
    }

    fn dbg(_: *RocOps, _: [*]const u8, _: usize) callconv(.c) void {}
    fn expectFailed(ops: *RocOps, _: [*]const u8, _: usize) callconv(.c) void {
        fromOps(ops).expect_failed = true;
    }
    fn crash(_: *RocOps, _: [*]const u8, _: usize) callconv(.c) void {
        @trap();
    }
};
