const std = @import("std");
const h = @import("common.zig");
const task = @import("task.zig");
const net = std.Io.net;

const Callback = h.abi.RocErasedCallable;
const Header = h.abi.Http_dispatchArg1Headers;
const T = h.abi.HttpListenerListen_rawResult;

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
    const target = r.head.target;
    if (!std.unicode.utf8ValidateSlice(target)) {
        return r.respond("Invalid request target", .{
            .status = .bad_request,
            .keep_alive = false,
        });
    }
    var target_parts = std.mem.splitScalar(u8, target, '?');
    // Reading the request body invalidates the server reader's header slices.
    const owned_path = h.str(target_parts.first());
    defer owned_path.decref(&h.host);
    const owned_query = h.str(target_parts.rest());
    defer owned_query.decref(&h.host);
    var fields: std.ArrayList(Header) = .empty;
    defer fields.deinit(h.A);
    defer for (fields.items) |field| field.decref(&h.host);
    var headers = r.iterateHeaders();
    while (headers.next()) |field| {
        if (!std.unicode.utf8ValidateSlice(field.name) or
            !std.unicode.utf8ValidateSlice(field.value))
        {
            return r.respond("Invalid UTF-8 in request header", .{
                .status = .bad_request,
                .keep_alive = false,
            });
        }
        try fields.ensureUnusedCapacity(h.A, 1);
        fields.appendAssumeCapacity(.{
            .name = h.str(field.name),
            .value = h.str(field.value),
        });
    }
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
    owned_query.incref(1);
    const owned_headers = h.abi.RocList(Header).fromSlice(
        fields.items,
        &h.host,
    );
    // The Roc list now owns the header strings.
    fields.clearRetainingCapacity();
    const reply = h.abi.roc_http_dispatch(cb, .{
        .method = switch (method) {
            .GET => .get,
            .HEAD => .head,
            .POST => .post,
            .PUT => .put,
            .DELETE => .delete,
            .CONNECT => .connect,
            .OPTIONS => .options,
            .TRACE => .trace,
            .PATCH => .patch,
            .QUERY => .query,
        },
        .path = owned_path,
        .query = owned_query,
        .body = h.str(body),
        .headers = owned_headers,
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
fn serve(listener: net.Server, cb: Callback, on_stop: Callback) void {
    defer h.abi.roc_deferred(on_stop);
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
export fn roc_http_listen(address: h.Str, callback: Callback, on_stop: Callback) T {
    defer address.decref(&h.host);
    const ip = net.IpAddress.parseLiteral(address.asSlice()) catch |e| {
        h.abi.decrefErasedCallable(callback, &h.host);
        h.abi.decrefErasedCallable(on_stop, &h.host);
        return h.fail(T, .{ .tag = .InvalidAddress, .payload = .{ .invalid_address = h.str(@errorName(e)) } });
    };
    // Only bind/listen is synchronous. This std.Io facade cannot start threads.
    var server = ip.listen(
        std.Io.Threaded.global_single_threaded.io(),
        .{ .reuse_address = true },
    ) catch |e| {
        h.abi.decrefErasedCallable(callback, &h.host);
        h.abi.decrefErasedCallable(on_stop, &h.host);
        return h.fail(T, .{ .tag = .BindFailed, .payload = .{ .bind_failed = h.str(@errorName(e)) } });
    };
    task.jobs.submit(.foreground, serve, .{ server, callback, on_stop }) catch |e| {
        server.deinit(h.io);
        h.abi.decrefErasedCallable(on_stop, &h.host);
        h.abi.decrefErasedCallable(callback, &h.host);
        return h.fail(T, .{ .tag = .SchedulingFailed, .payload = .{ .scheduling_failed = h.str(@errorName(e)) } });
    };
    return h.ok(T, .{});
}
