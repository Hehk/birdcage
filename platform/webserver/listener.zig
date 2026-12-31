const std = @import("std");
const h = @import("common.zig");
const task = @import("task.zig");
const net = std.Io.net;

const Callback = h.abi.RocErasedCallable;
const Header = h.abi.Http_dispatchArg1Headers;
const Bind = h.abi.HttpListenerBindResult;
const Serve = h.abi.HttpListenerServe_rawResult;

var listeners: std.AutoHashMapUnmanaged(u64, net.Server) = .empty;
var connections: std.AutoHashMapUnmanaged(net.Socket.Handle, u64) = .empty;
var next_id: u64 = 0;

fn handle(id: u64, stream: net.Stream, cb: Callback) !void {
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
    if (!listeners.contains(id)) return;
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
    if (!listeners.contains(id)) return;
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

fn connection(id: u64, stream: net.Stream, cb: Callback) void {
    defer h.abi.decrefErasedCallable(cb, &h.host);
    defer {
        // Untrack before close can yield and the fd can be reused.
        _ = connections.remove(stream.socket.handle);
        stream.close(h.io);
    }
    if (!listeners.contains(id)) return;
    handle(id, stream, cb) catch |e| {
        if (listeners.contains(id)) std.debug.print("HTTP request: {t}\n", .{e});
    };
}

fn submitConnection(id: u64, stream: net.Stream, cb: Callback) !void {
    try connections.putNoClobber(h.A, stream.socket.handle, id);
    errdefer _ = connections.remove(stream.socket.handle);
    h.abi.increfErasedCallable(cb, 1);
    errdefer h.abi.decrefErasedCallable(cb, &h.host);
    try task.jobs.submit(.foreground, connection, .{ id, stream, cb });
}

export fn roc_http_serve(id: u64, cb: Callback) Serve {
    defer h.abi.decrefErasedCallable(cb, &h.host);
    var server = listeners.get(id) orelse return h.fail(Serve, .listener_closed);
    defer roc_http_close(id);
    while (listeners.contains(id)) {
        const stream = server.accept(h.io) catch |e| {
            if (!listeners.contains(id)) break;
            return h.fail(Serve, switch (e) {
                error.ProcessFdQuotaExceeded => .process_fd_quota_exceeded,
                error.SystemFdQuotaExceeded => .system_fd_quota_exceeded,
                error.SystemResources => .system_resources,
                error.SocketNotListening => .socket_not_listening,
                error.NetworkDown => .network_down,
                error.WouldBlock => .would_block,
                error.ConnectionAborted => .connection_aborted,
                error.BlockedByFirewall => .blocked_by_firewall,
                error.ProtocolFailure => .protocol_failure,
                error.Canceled => .canceled,
                error.Unexpected => .unexpected,
            });
        };
        if (!listeners.contains(id)) {
            stream.close(h.io);
            break;
        }
        submitConnection(id, stream, cb) catch {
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
    return h.ok(Serve, .{});
}

export fn roc_http_close(id: u64) void {
    var entry = listeners.fetchRemove(id) orelse return;
    // Closing the fd alone doesn't wake an in-flight io_uring accept.
    _ = std.os.linux.shutdown(entry.value.socket.handle, std.os.linux.SHUT.RDWR);
    // Wake running handlers and disable queued sockets without taking ownership.
    var active = connections.iterator();
    while (active.next()) |conn| {
        if (conn.value_ptr.* == id) _ = std.os.linux.shutdown(conn.key_ptr.*, std.os.linux.SHUT.RDWR);
    }
    entry.value.deinit(h.io);
}

export fn roc_http_bind(address: h.Str) Bind {
    defer address.decref(&h.host);
    const ip = net.IpAddress.parseLiteral(address.asSlice()) catch |e|
        return h.fail(Bind, .{ .tag = .InvalidAddress, .payload = .{ .invalid_address = h.str(@errorName(e)) } });
    // Only bind/listen is synchronous. This std.Io facade cannot start threads.
    var server = ip.listen(std.Io.Threaded.global_single_threaded.io(), .{ .reuse_address = true }) catch |e|
        return h.fail(Bind, .{ .tag = .BindFailed, .payload = .{ .bind_failed = h.str(@errorName(e)) } });
    next_id += 1;
    listeners.put(h.A, next_id, server) catch |e| {
        server.deinit(h.io);
        return h.fail(Bind, .{ .tag = .BindFailed, .payload = .{ .bind_failed = h.str(@errorName(e)) } });
    };
    return h.ok(Bind, next_id);
}
