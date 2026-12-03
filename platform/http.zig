const std = @import("std");
const h = @import("common.zig");
const T = h.abi.HttpSendResult;
const Request = h.abi.HttpSendArgs;

const network = @import("network.zig");
const Reply = struct { status: u16, headers: []std.http.Header, body: []u8 };
fn send(arena: std.mem.Allocator, req: *const Request) anyerror!Reply {
    var client: std.http.Client = .{ .allocator = h.A, .io = network.pool.io() };
    defer client.deinit();
    const method = std.meta.stringToEnum(std.http.Method, req.method.asSlice()) orelse return error.InvalidMethod;
    const uri = try std.Uri.parse(req.url.asSlice());
    const headers = try h.A.alloc(std.http.Header, req.headers.len());
    defer h.A.free(headers);
    for (headers, req.headers.items()) |*header, *field| {
        const name = field.name.asSlice();
        if (name.len == 0) return error.InvalidHeader;
        for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", ch) == null) return error.InvalidHeader;
        for (field.value.asSlice()) |ch| if ((ch < 32 and ch != '\t') or ch == 127) return error.InvalidHeader;
        header.* = .{ .name = name, .value = field.value.asSlice() };
    }
    var r = try client.request(method, uri, .{ .keep_alive = false, .redirect_behavior = .unhandled, .extra_headers = headers, .headers = .{ .accept_encoding = .omit } });
    defer r.deinit();
    if (method.requestHasBody()) {
        try r.sendBodyComplete(@constCast(req.body.items()));
    } else if (req.body.len() == 0) {
        try r.sendBodiless();
    } else return error.MethodDoesNotAcceptBody;
    var response = try r.receiveHead(&.{});
    var fields: std.ArrayList(std.http.Header) = .empty;
    var it = response.head.iterateHeaders();
    while (it.next()) |field| {
        if (!std.unicode.utf8ValidateSlice(field.value)) return error.InvalidHeader;
        try fields.append(arena, .{ .name = try std.ascii.allocLowerString(arena, field.name), .value = try arena.dupe(u8, field.value) });
    }
    var buffer: [8192]u8 = undefined;
    const bytes = try response.reader(&buffer).allocRemaining(arena, .unlimited);
    return .{ .status = @backingInt(response.head.status), .headers = fields.items, .body = bytes };
}

fn fetch(arena: std.mem.Allocator, req: *const Request) anyerror!Reply {
    return network.run(send, .{ arena, req });
}
const Finish = union(enum) { response: anyerror!Reply, timeout: std.Io.Cancelable!void };
fn timed(arena: std.mem.Allocator, req: *const Request) !Reply {
    if (req.timeout_ms == 0) return error.InvalidTimeout;
    var completions: [2]Finish = undefined;
    var select = std.Io.Select(Finish).init(h.io, &completions);
    defer select.cancelDiscard();
    try select.concurrent(.timeout, std.Io.sleep, .{ h.io, .fromNanoseconds(@as(i96, req.timeout_ms) * std.time.ns_per_ms), .awake });
    try select.concurrent(.response, fetch, .{ arena, req });
    return switch (try select.await()) {
        .timeout => error.Timeout,
        .response => |result| result,
    };
}
export fn roc_http_send(req: Request) T {
    defer req.decref(&h.host);
    var arena = std.heap.ArenaAllocator.init(h.A);
    defer arena.deinit();
    const reply = timed(arena.allocator(), &req) catch |e| return h.fail(T, h.str(@errorName(e)));
    const headers = h.abi.RocList(h.abi.HttpSendOkHeaders).allocate(reply.headers.len, &h.host);
    for (reply.headers, 0..) |field, i| headers.elements_ptr.?[i] = .{ .name = h.str(field.name), .value = h.str(field.value) };
    return h.ok(T, h.abi.HttpSendOk{ .status = reply.status, .body = h.Bytes.fromSlice(reply.body, &h.host), .headers = headers });
}
