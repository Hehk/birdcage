const std = @import("std");

pub const Priority = enum { foreground, background };
pub const Job = struct { run: *const fn (*Job) void, next: ?*Job = null };
const Fifo = struct {
    head: ?*Job = null,
    tail: ?*Job = null,
    len: usize = 0,
    fn push(q: *Fifo, j: *Job) void {
        if (q.tail) |t| t.next = j else q.head = j;
        q.tail = j;
        q.len += 1;
    }
    fn pop(q: *Fifo) *Job {
        const j = q.head.?;
        q.head = j.next;
        j.next = null;
        if (q.head == null) q.tail = null;
        q.len -= 1;
        return j;
    }
};
pub const Limits = struct {
    in_flight: usize = 64,
    general: usize = 60,
    waiting: usize = 4096,
    background_waiting: usize = 4032,
};
pub const Scheduler = struct {
    io: std.Io,
    limits: Limits,
    fibers: std.Io.Group = .init,
    scheduled: usize = 0,
    foreground: Fifo = .{},
    background: Fifo = .{},
    active: usize = 0,
    active_bg: usize = 0,
    streak: u8 = 0,

    pub fn init(s: *Scheduler, io: std.Io, limits: Limits) void {
        std.debug.assert(limits.general > 0 and
            limits.general <= limits.in_flight and
            limits.background_waiting <= limits.waiting);
        s.* = .{ .io = io, .limits = limits };
    }
    pub fn submit(
        s: *Scheduler,
        p: Priority,
        comptime f: anytype,
        args: std.meta.ArgsTuple(@TypeOf(f)),
    ) !void {
        const Call = struct {
            job: Job,
            args: @TypeOf(args),
            fn invoke(j: *Job) void {
                const call: *@This() = @fieldParentPtr("job", j);
                defer std.heap.c_allocator.destroy(call);
                @call(.auto, f, call.args);
            }
        };
        const waiting = s.foreground.len + s.background.len;
        if (waiting >= s.limits.waiting or
            (p == .background and
                s.background.len >= s.limits.background_waiting))
        {
            return error.QueueFull;
        }
        const call = try std.heap.c_allocator.create(Call);
        errdefer std.heap.c_allocator.destroy(call);
        const foreground = s.foreground.len + @intFromBool(p == .foreground);
        const background = @min(
            s.background.len + @intFromBool(p == .background),
            s.limits.general - s.active_bg,
        );
        const ready = s.active + foreground + background;
        if (s.scheduled < @min(ready, s.limits.in_flight)) {
            try s.fibers.concurrent(s.io, drain, .{s});
            s.scheduled += 1;
        }
        call.* = .{ .job = .{ .run = Call.invoke }, .args = args };
        const queue = if (p == .foreground) &s.foreground else &s.background;
        queue.push(&call.job);
    }
    fn take(s: *Scheduler) ?struct { *Job, Priority } {
        const bg = s.background.len != 0 and s.active_bg < s.limits.general;
        if (s.foreground.len != 0 and (!bg or s.streak < 8)) {
            s.streak = if (bg) s.streak + 1 else 0;
            return .{ s.foreground.pop(), .foreground };
        }
        if (!bg) return null;
        s.streak = 0;
        s.active_bg += 1;
        return .{ s.background.pop(), .background };
    }
    // A stack is allocated only for runnable work. Reuse it when a waiting
    // job becomes eligible; no waiting job owns a fiber or a DB connection.
    fn drain(s: *Scheduler) void {
        defer s.scheduled -= 1;
        while (s.take()) |entry| {
            const j, const p = entry;
            s.active += 1;
            j.run(j);
            s.active -= 1;
            if (p == .background) s.active_bg -= 1;
            // A stream of immediately completing callbacks must not prevent
            // the loop from harvesting socket completions.
            if (s.foreground.len + s.background.len != 0) {
                s.io.sleep(.fromNanoseconds(1), .awake) catch unreachable;
            }
        }
    }
    pub fn finish(s: *Scheduler) void {
        s.fibers.await(s.io) catch unreachable;
        std.debug.assert(s.active == 0 and
            s.background.len + s.foreground.len == 0);
    }
};
