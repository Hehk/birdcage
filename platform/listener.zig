const std = @import("std");
const h = @import("common.zig");
const task = @import("task.zig");
const net = std.Io.net;

const Callback = h.abi.RocErasedCallable;
const T = h.abi.HttpListenerListenResult;

fn handle(stream: net.Stream, cb: Callback) !void {
    defer stream.close(h.io);
    var in: [8192]u8 = undefined;
    var out: [8192]u8 = undefined;
    const file: std.Io.File = .{
        .handle = stream.socket.handle,
        .flags = .{ .nonblocking = false },
    };
    var reader = file.readerStreaming(h.io, &in);
    var writer = file.writerStreaming(h.io, &out);
    var http = std.http.Server.init(&reader.interface, &writer.interface);
    var r = try http.receiveHead();
    const method = r.head.method;
    if (method != .GET and method != .POST) {
        return r.respond("Method not allowed", .{
            .status = .method_not_allowed,
            .keep_alive = false,
        });
    }
    const path = std.mem.sliceTo(r.head.target, '?');
    if (!std.unicode.utf8ValidateSlice(path)) {
        return r.respond("Invalid path", .{
            .status = .bad_request,
            .keep_alive = false,
        });
    }
    // Reading the request body invalidates the server reader's header slices.
    const owned_path = h.str(path);
    defer owned_path.decref(&h.host);
    var auth = h.Str.empty();
    var headers = r.iterateHeaders();
    while (headers.next()) |field| {
        if (std.ascii.eqlIgnoreCase(field.name, "authorization")) {
            if (std.unicode.utf8ValidateSlice(field.value)) {
                auth = h.str(field.value);
            }
            break;
        }
    }
    defer auth.decref(&h.host);
    const body_reader = try r.readerExpectContinue(&.{});
    const body = body_reader.allocRemaining(h.A, .limited(65536)) catch |e| {
        return switch (e) {
            error.StreamTooLong => r.respond("Body too large", .{
                .status = .payload_too_large,
                .keep_alive = false,
            }),
            else => e,
        };
    };
    defer h.A.free(body);
    if (!std.unicode.utf8ValidateSlice(body)) {
        return r.respond("Invalid UTF-8", .{
            .status = .bad_request,
            .keep_alive = false,
        });
    }
    h.abi.increfErasedCallable(cb, 1);
    owned_path.incref(1);
    auth.incref(1);
    const reply = h.abi.roc_http_dispatch(cb, .{
        .method = h.str(@tagName(method)),
        .path = owned_path,
        .body = h.str(if (method == .GET) "" else body),
        .authorization = auth,
    });
    defer reply.decref(&h.host);
    if (reply.status < 200 or reply.status > 999) {
        return r.respond("Invalid response status", .{
            .status = .internal_server_error,
            .keep_alive = false,
        });
    }
    try r.respond(reply.body.asSlice(), .{
        .status = @fromBackingInt(@intCast(reply.status)),
        .keep_alive = false,
        .extra_headers = &.{.{
            .name = "Content-Type",
            .value = reply.content_type.asSlice(),
        }},
    });
}
fn connection(stream: net.Stream, cb: Callback) void {
    handle(stream, cb) catch |e| {
        std.debug.print("HTTP request: {t}\n", .{e});
    };
}
fn serve(listener: net.Server, cb: Callback) void {
    var server = listener;
    defer server.deinit(h.io);
    defer h.abi.decrefErasedCallable(cb, &h.host);
    while (true) {
        const stream = server.accept(h.io) catch |e| {
            std.debug.print("HTTP accept: {t}\n", .{e});
            return;
        };
        h.abi.increfErasedCallable(cb, 1);
        task.jobs.submit(.foreground, ownedConnection, .{ stream, cb }) catch {
            h.abi.decrefErasedCallable(cb, &h.host);
            // Don't let a non-reading client block the accept loop.
            const msg = "HTTP/1.1 503 Service Unavailable\r\n" ++
                "Content-Length: 0\r\n" ++
                "Connection: close\r\n\r\n";
            _ = std.os.linux.sendto(
                stream.socket.handle,
                msg.ptr,
                msg.len,
                std.os.linux.MSG.DONTWAIT | std.os.linux.MSG.NOSIGNAL,
                null,
                0,
            );
            stream.close(h.io);
        };
    }
}
fn ownedConnection(stream: net.Stream, cb: Callback) void {
    defer h.abi.decrefErasedCallable(cb, &h.host);
    connection(stream, cb);
}
fn listen(addr: []const u8, cb: Callback) !void {
    const ip = try net.IpAddress.parseLiteral(addr);
    // Only bind/listen is synchronous. This std.Io facade cannot start threads.
    var server = try ip.listen(
        std.Io.Threaded.global_single_threaded.io(),
        .{ .reuse_address = true },
    );
    errdefer server.deinit(h.io);
    try task.jobs.submit(.foreground, serve, .{ server, cb });
}
export fn roc_http_listen(address: h.Str, callback: Callback) T {
    defer address.decref(&h.host);
    listen(address.asSlice(), callback) catch |e| {
        h.abi.decrefErasedCallable(callback, &h.host);
        return h.fail(T, h.str(@errorName(e)));
    };
    return h.ok(T, .{});
}
