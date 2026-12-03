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
pub const Limits = struct { workers: usize = 64, general: usize = 60, waiting: usize = 4096, background_waiting: usize = 4032 };
pub const Scheduler = struct {
    io: std.Io,
    limits: Limits,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    drained: std.Io.Condition = .init,
    workers: std.Io.Group = .init,
    stopping: bool = false,
    started: usize = 0,
    foreground: Fifo = .{},
    background: Fifo = .{},
    active: usize = 0,
    active_bg: usize = 0,
    streak: u8 = 0,

    pub fn init(s: *Scheduler, io: std.Io, limits: Limits) void {
        std.debug.assert(limits.general > 0 and limits.general <= limits.workers and limits.background_waiting <= limits.waiting);
        s.* = .{ .io = io, .limits = limits };
    }
    pub fn submit(s: *Scheduler, p: Priority, comptime f: anytype, args: std.meta.ArgsTuple(@TypeOf(f))) !void {
        const Call = struct {
            job: Job,
            args: @TypeOf(args),
            fn invoke(j: *Job) void {
                const call: *@This() = @fieldParentPtr("job", j);
                defer std.heap.c_allocator.destroy(call);
                @call(.auto, f, call.args);
            }
        };
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        if (s.stopping) return error.Stopping;
        if (s.foreground.len + s.background.len >= s.limits.waiting or (p == .background and s.background.len >= s.limits.background_waiting)) return error.QueueFull;
        const call = try std.heap.c_allocator.create(Call);
        errdefer std.heap.c_allocator.destroy(call);
        const ready = s.active + s.foreground.len + @intFromBool(p == .foreground) +
            @min(s.background.len + @intFromBool(p == .background), s.limits.general - s.active_bg);
        if (s.started < @min(ready, s.limits.workers)) {
            try s.workers.concurrent(s.io, worker, .{s});
            s.started += 1;
        }
        call.* = .{ .job = .{ .run = Call.invoke }, .args = args };
        (if (p == .foreground) &s.foreground else &s.background).push(&call.job);
        s.changed.signal(s.io);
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
    fn worker(s: *Scheduler) void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        while (!s.stopping) {
            const j, const p = s.take() orelse {
                s.changed.waitUncancelable(s.io, &s.mutex);
                continue;
            };
            s.active += 1;
            s.mutex.unlock(s.io);
            j.run(j);
            s.mutex.lockUncancelable(s.io);
            s.active -= 1;
            if (p == .background) s.active_bg -= 1;
            if (s.active == 0 and s.foreground.len + s.background.len == 0) s.drained.signal(s.io);
        }
    }
    // Wait for descendants as well as jobs present when main returned.
    pub fn finish(s: *Scheduler) void {
        s.mutex.lockUncancelable(s.io);
        while (s.active != 0 or s.foreground.len + s.background.len != 0) s.drained.waitUncancelable(s.io, &s.mutex);
        s.stopping = true;
        s.changed.broadcast(s.io);
        s.mutex.unlock(s.io);
        s.workers.await(s.io) catch unreachable;
    }
};
