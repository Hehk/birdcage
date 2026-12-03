const std = @import("std");
const h = @import("common.zig");
const task = @import("task.zig");
const c = task.c;
const T = h.abi.HttpSendResult;
const Request = h.abi.HttpSendArgs;
fn set(e: *c.CURL, option: c.CURLoption, value: anytype) !void {
    if (c.curl_easy_setopt(e, option, value) != c.CURLE_OK) return error.CurlOption;
}
fn receive(data: [*]const u8, size: usize, n: usize, ctx: ?*anyopaque) callconv(.c) usize {
    const body: *std.ArrayList(u8) = @ptrCast(@alignCast(ctx.?));
    const len = size * n;
    body.appendSlice(h.A, data[0..len]) catch return 0;
    return len;
}
fn transfer(e: *c.CURL) !c.CURLcode {
    if (!task.running()) return c.curl_easy_perform(e);
    const m = c.curl_multi_init() orelse return error.OutOfMemory;
    defer _ = c.curl_multi_cleanup(m);
    if (c.curl_multi_add_handle(m, e) != c.CURLM_OK) return error.CurlMulti;
    defer _ = c.curl_multi_remove_handle(m, e);
    var fds: std.ArrayList(c.curl_waitfd) = .empty;
    defer fds.deinit(h.A);
    while (true) {
        var active: c_int = 0;
        if (c.curl_multi_perform(m, &active) != c.CURLM_OK) return error.CurlMulti;
        if (active == 0) {
            var remaining: c_int = 0;
            const msg = c.curl_multi_info_read(m, &remaining);
            if (msg == null or msg.*.msg != c.CURLMSG_DONE) return error.CurlMulti;
            return msg.*.data.result;
        }
        // Drive this transfer again only when a curl socket or deadline is ready.
        var count: c_uint = 0;
        if (c.curl_multi_waitfds(m, null, 0, &count) != c.CURLM_OK) return error.CurlWait;
        try fds.resize(h.A, count);
        if (count > 0 and c.curl_multi_waitfds(m, fds.items.ptr, count, &count) != c.CURLM_OK) return error.CurlWait;
        var ms: c_long = -1;
        if (c.curl_multi_timeout(m, &ms) != c.CURLM_OK) return error.CurlWait;
        try task.wait(fds.items[0..count], if (ms < 0) 1000 else @intCast(ms));
    }
}
fn token(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", ch) == null) return false;
    return true;
}
fn send(req: *const Request) !T {
    if (req.timeout_ms == 0 or req.timeout_ms > std.math.maxInt(c_long)) return error.InvalidTimeout;
    const e = c.curl_easy_init() orelse return error.OutOfMemory;
    defer c.curl_easy_cleanup(e);
    const url = try h.cstr(req.url.asSlice());
    defer h.A.free(url);
    try set(e, c.CURLOPT_URL, url.ptr);
    try set(e, c.CURLOPT_PROTOCOLS_STR, @as([*:0]const u8, "http,https"));
    if (!token(req.method.asSlice())) return error.InvalidMethod;
    const method = try h.cstr(req.method.asSlice());
    defer h.A.free(method);
    try set(e, c.CURLOPT_CUSTOMREQUEST, method.ptr);
    try set(e, c.CURLOPT_TIMEOUT_MS, @as(c_long, @intCast(req.timeout_ms)));
    var headers: [*c]c.curl_slist = null;
    defer c.curl_slist_free_all(headers);
    for (req.headers.items()) |hdr| {
        if (!token(hdr.name.asSlice())) return error.InvalidHeader;
        for (hdr.value.asSlice()) |ch| if ((ch < 32 and ch != '\t') or ch == 127) return error.InvalidHeader;
        const field = try std.fmt.allocPrintSentinel(h.A, "{s}{s}{s}", .{ hdr.name.asSlice(), if (hdr.value.isEmpty()) ";" else ": ", hdr.value.asSlice() }, 0);
        defer h.A.free(field);
        headers = c.curl_slist_append(headers, field.ptr) orelse return error.OutOfMemory;
    }
    try set(e, c.CURLOPT_HTTPHEADER, headers);
    const body = req.body.items();
    if (body.len != 0) {
        try set(e, c.CURLOPT_POSTFIELDSIZE_LARGE, @as(c.curl_off_t, @intCast(body.len)));
        try set(e, c.CURLOPT_POSTFIELDS, body.ptr);
    }
    if (std.mem.eql(u8, method, "HEAD")) try set(e, c.CURLOPT_NOBODY, @as(c_long, 1));
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(h.A);
    try set(e, c.CURLOPT_WRITEFUNCTION, &receive);
    try set(e, c.CURLOPT_WRITEDATA, &bytes);
    const rc = try transfer(e);
    if (rc != c.CURLE_OK) return h.fail(T, h.str(std.mem.span(c.curl_easy_strerror(rc))));
    var status: c_long = 0;
    if (c.curl_easy_getinfo(e, c.CURLINFO_RESPONSE_CODE, &status) != c.CURLE_OK) return error.CurlInfo;
    var fields: std.ArrayList(h.abi.HttpSendOkHeaders) = .empty;
    defer fields.deinit(h.A);
    errdefer for (fields.items) |hdr| hdr.decref(&h.host);
    var hdr = c.curl_easy_nextheader(e, c.CURLH_HEADER, -1, null);
    while (hdr != null) : (hdr = c.curl_easy_nextheader(e, c.CURLH_HEADER, -1, hdr)) {
        const value = std.mem.span(hdr.*.value);
        if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidHeader;
        const name = try std.ascii.allocLowerString(h.A, std.mem.span(hdr.*.name));
        defer h.A.free(name);
        try fields.ensureUnusedCapacity(h.A, 1);
        fields.appendAssumeCapacity(.{ .name = h.str(name), .value = h.str(value) });
    }
    return h.ok(T, h.abi.HttpSendOk{
        .status = @intCast(status),
        .headers = h.abi.RocList(h.abi.HttpSendOkHeaders).fromSlice(fields.items, &h.host),
        .body = h.Bytes.fromSlice(bytes.items, &h.host),
    });
}
export fn roc_http_send(req: Request) T {
    defer req.decref(&h.host);
    return send(&req) catch |e| h.fail(T, h.str(@errorName(e)));
}
