const std = @import("std");
const h = @import("hegel");
const Bytes = []const u8;

fn ok(rc: h.hegel_result_t) !void {
    if (rc != h.HEGEL_OK) {
        std.log.err("libhegel: {d}", .{rc});
        return error.Hegel;
    }
}

fn string(s: Bytes) h.hegel_string_t {
    return .{ .data = s.ptr, .len = s.len };
}

fn draw(ctx: *h.hegel_context_t, tc: *h.hegel_test_case_t, min: i64, max: i64) !u8 {
    var n: i64 = undefined;
    const result = h.hegel_generate_integer(ctx, tc, min, max, &n);
    if (result == h.HEGEL_E_STOP_TEST) return error.Overrun;
    try ok(result);
    return @intCast(n);
}

fn schedule(ctx: *h.hegel_context_t, tc: *h.hegel_test_case_t, alphabet: Bytes, buf: []u8) !Bytes {
    const len = try draw(ctx, tc, 1, @intCast(buf.len));
    for (buf[0..len], 0..) |*step, i| {
        const index = try draw(ctx, tc, @intFromBool(i == 0), @intCast(alphabet.len - 1));
        step.* = alphabet[index];
    }
    return buf[0..len];
}

pub fn check(io: std.Io, alphabet: Bytes, comptime run: anytype) !u8 {
    const ctx = h.hegel_context_new() orelse return error.NoContext;
    defer _ = h.hegel_context_free(ctx);
    var settings: ?*h.hegel_settings_t = null;
    try ok(h.hegel_settings_new(ctx, &settings));
    defer _ = h.hegel_settings_free(ctx, settings);
    try ok(h.hegel_settings_set_test_cases(ctx, settings, 20));
    try ok(h.hegel_settings_set_database(ctx, settings, null));
    var engine: ?*h.hegel_run_t = null;
    try ok(h.hegel_run_start(ctx, settings, null, null, &engine));
    defer _ = h.hegel_run_free(ctx, engine);
    var count: usize = 0;
    while (true) {
        var next: ?*h.hegel_test_case_t = null;
        try ok(h.hegel_next_test_case(ctx, engine, &next));
        const tc = next orelse break;
        defer _ = h.hegel_test_case_free(ctx, tc);
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        var buf: [5]u8 = undefined;
        const trace = schedule(ctx, tc, alphabet, &buf) catch |err| switch (err) {
            error.Overrun => {
                try ok(h.hegel_mark_complete(ctx, tc, h.HEGEL_STATUS_OVERRUN, null, null, null));
                continue;
            },
            else => return err,
        };
        if (try run(io, arena.allocator(), trace)) |detail| {
            try ok(h.hegel_mark_complete(ctx, tc, h.HEGEL_STATUS_INTERESTING, &string("durability"), &string("recovery failed"), &string(detail)));
        } else {
            try ok(h.hegel_mark_complete(ctx, tc, h.HEGEL_STATUS_VALID, null, null, null));
        }
        count += 1;
    }
    var result: ?*h.hegel_run_result_t = null;
    try ok(h.hegel_run_result(ctx, engine, &result));
    defer _ = h.hegel_run_result_free(ctx, result);
    var status: h.hegel_run_status_t = undefined;
    try ok(h.hegel_run_result_status(ctx, result, &status));
    if (status == h.HEGEL_RUN_STATUS_PASSED) {
        std.debug.print("Passed {d} crash schedules\n", .{count});
        return 0;
    }
    var message: [*c]const h.hegel_string_t = null;
    if (status == h.HEGEL_RUN_STATUS_ERROR) {
        try ok(h.hegel_run_result_error(ctx, result, &message));
        if (message != null) std.log.err("{s}", .{message.*.data[0..message.*.len]});
        return error.Hegel;
    }
    var failure: ?*h.hegel_failure_t = null;
    try ok(h.hegel_run_result_failure(ctx, result, 0, &failure));
    defer _ = h.hegel_failure_free(ctx, failure);
    try ok(h.hegel_failure_diagnostic(ctx, failure, &message));
    if (message != null) std.debug.print("{s}\n", .{message.*.data[0..message.*.len]});
    return 1;
}
