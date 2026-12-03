const std = @import("std");
const h = @import("common.zig");
const task = @import("task.zig");
const c = task.c;
const T = h.abi.HttpListenerListenResult;
fn dispatch(req: ?*c.evhttp_request, ptr: ?*anyopaque) callconv(.c) void {
    const method: []const u8 = switch (c.evhttp_request_get_command(req)) {
        c.EVHTTP_REQ_GET => "GET",
        c.EVHTTP_REQ_POST => "POST",
        else => {
            c.evhttp_send_error(req, 405, null);
            return;
        },
    };
    const uri = c.evhttp_request_get_evhttp_uri(req);
    const path_ptr = if (uri != null) c.evhttp_uri_get_path(uri) else null;
    const path = if (path_ptr != null) std.mem.span(path_ptr) else "/";
    const header = c.evhttp_find_header(c.evhttp_request_get_input_headers(req), "Authorization");
    const auth = if (header != null) std.mem.span(header) else "";
    const input = c.evhttp_request_get_input_buffer(req);
    const length = c.evbuffer_get_length(input);
    const body: []const u8 = if (length == 0 or std.mem.eql(u8, method, "GET")) "" else blk: {
        const data = c.evbuffer_pullup(input, -1) orelse {
            c.evhttp_send_error(req, 500, null);
            return;
        };
        break :blk data[0..length];
    };
    if (!std.unicode.utf8ValidateSlice(path) or !std.unicode.utf8ValidateSlice(body)) {
        c.evhttp_send_error(req, 400, null);
        return;
    }
    const callback: h.abi.RocErasedCallable = @ptrCast(ptr);
    h.abi.increfErasedCallable(callback, 1);
    const reply = h.abi.roc_http_dispatch(callback, .{
        .method = h.str(method),
        .path = h.str(path),
        .body = h.str(body),
        .authorization = h.str(if (std.unicode.utf8ValidateSlice(auth)) auth else ""),
    });
    defer reply.decref(&h.host);
    if (reply.status < 100 or reply.status > 999) {
        c.evhttp_send_error(req, 500, null);
        return;
    }
    const out = c.evhttp_request_get_output_buffer(req);
    const bytes = reply.body.asSlice();
    if (c.evbuffer_add(out, bytes.ptr, bytes.len) != 0) {
        c.evhttp_send_error(req, 500, null);
        return;
    }
    _ = c.evhttp_add_header(c.evhttp_request_get_output_headers(req), "Content-Type", "text/plain; charset=utf-8");
    c.evhttp_send_reply(req, reply.status, null, out);
}
fn listen(address: []const u8, callback: h.abi.RocErasedCallable) !void {
    const split = std.mem.lastIndexOfScalar(u8, address, ':') orelse return error.InvalidAddress;
    const hostname = try h.cstr(std.mem.trim(u8, address[0..split], "[]"));
    defer h.A.free(hostname);
    const port = try std.fmt.parseInt(u16, address[split + 1 ..], 10);
    const http = c.evhttp_new(task.base) orelse return error.OutOfMemory;
    errdefer c.evhttp_free(http);
    c.evhttp_set_max_body_size(http, 65536);
    c.evhttp_set_allowed_methods(http, c.EVHTTP_REQ_GET | c.EVHTTP_REQ_POST);
    c.evhttp_set_gencb(http, dispatch, callback);
    if (c.evhttp_bind_socket(http, hostname, port) != 0) return error.BindFailed;
}
export fn roc_http_listen(address: h.Str, callback: h.abi.RocErasedCallable) T {
    defer address.decref(&h.host);
    listen(address.asSlice(), callback) catch |e| {
        h.abi.decrefErasedCallable(callback, &h.host);
        return h.fail(T, h.str(@errorName(e)));
    };
    return h.ok(T, .{});
}
