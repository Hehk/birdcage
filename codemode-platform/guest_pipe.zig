//! Stable wire format: pinned guests can predate the currently running worker.
const std = @import("std");

pub const value_limit = 64 * 1024;
pub const Call = union(enum) {
    write: struct { path: []const u8, content: []const u8 },
    edit: struct { path: []const u8, oldText: []const u8, newText: []const u8 },
    bash: []const u8,
};

pub const Header = [5]u8;
pub const Kind = enum(u8) {
    read = 'R',
    call = 'C',
    ok = 'O',
    err = 'E',

    pub fn limit(kind: Kind) usize {
        return if (kind == .call) 1 << 20 else value_limit;
    }
};

pub fn encode(kind: Kind, size: usize) !Header {
    if (size > kind.limit()) return error.FrameTooLarge;
    var header: Header = undefined;
    header[0] = @backingInt(kind);
    std.mem.writeInt(u32, header[1..5], @intCast(size), .big);
    return header;
}

pub fn decode(header: *const Header) !struct { kind: Kind, size: usize } {
    const kind = std.enums.fromInt(Kind, header[0]) orelse return error.InvalidFrame;
    const size = std.mem.readInt(u32, header[1..5], .big);
    if (size > kind.limit()) return error.FrameTooLarge;
    return .{ .kind = kind, .size = size };
}
