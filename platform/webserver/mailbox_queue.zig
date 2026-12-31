const std = @import("std");
const linux = std.os.linux;

// One receiver on the single-threaded event loop.
pub fn MailboxQueue(comptime Message: type) type {
    return struct {
        const Self = @This();
        pub const Next = union(enum) { wake, message: Message, closed };

        buffer: [64]Message = undefined,
        queue: std.Io.Queue(Message) = undefined,
        wakeup: ?std.Io.File = null,
        needs_signal: bool = false,
        wake_pending: bool = false,

        pub fn init(self: *Self) void {
            self.* = .{};
            self.queue = .init(&self.buffer);
        }

        pub fn deinit(self: *Self, io: std.Io) void {
            if (self.wakeup) |file| file.close(io);
        }

        pub fn drained(self: *const Self) bool {
            const queue = &self.queue.type_erased;
            return queue.closed and queue.len == 0 and !self.wake_pending;
        }

        pub fn send(self: *Self, io: std.Io, message: Message) error{Closed}!void {
            try self.queue.putOneUncancelable(io, message);
            self.signal();
        }

        pub fn notify(self: *Self) void {
            // Writes from requests being drained on close can still affect queued work.
            if (self.wake_pending or self.drained()) return;
            self.wake_pending = true;
            self.signal();
        }

        pub fn next(self: *Self, io: std.Io, comptime take_wake: bool) Next {
            var messages: [1]Message = undefined;
            while (true) {
                if (take_wake and self.wake_pending) {
                    self.wake_pending = false;
                    return .wake;
                }
                const n = self.queue.getUncancelable(io, &messages, 0) catch {
                    self.wake_pending = false;
                    return .closed;
                };
                if (n != 0) return .{ .message = messages[0] };
                self.wait(io);
            }
        }

        pub fn close(self: *Self, io: std.Io) void {
            self.queue.close(io);
            self.signal();
        }

        // Blocking Queue.get sometimes stays asleep across REPL compilation on io_uring.
        fn wait(self: *Self, io: std.Io) void {
            if (self.wakeup == null) {
                const fd = linux.eventfd(0, linux.EFD.CLOEXEC);
                if (linux.errno(fd) != .SUCCESS) @panic("cannot open mailbox eventfd");
                self.wakeup = .{ .handle = @intCast(fd), .flags = .{ .nonblocking = false } };
            }
            self.needs_signal = true;
            var count: [8]u8 = undefined;
            _ = self.wakeup.?.readStreaming(io, &.{&count}) catch @panic("mailbox wait failed");
        }

        fn signal(self: *Self) void {
            // At most one write per armed read: the eventfd counter cannot fill.
            if (!self.needs_signal) return;
            self.needs_signal = false;
            const one: u64 = 1;
            while (true) {
                const n = linux.write(self.wakeup.?.handle, std.mem.asBytes(&one), @sizeOf(u64));
                if (n == @sizeOf(u64)) return;
                if (linux.errno(n) != .INTR) @panic("mailbox wakeup failed");
            }
        }
    };
}
