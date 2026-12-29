//! Console output. Every status message goes through here.

const std = @import("std");
const sys = @import("sys.zig");

pub var fd: sys.fd_t = 2;
pub var prefix: []const u8 = "yoe-init: ";

pub fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
    sys.writeAll(fd, prefix) catch {};
    sys.writeAll(fd, msg) catch {};
    sys.writeAll(fd, "\n") catch {};
}
