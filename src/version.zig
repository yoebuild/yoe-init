//! Version comparison for update gating.

const std = @import("std");

/// Compares two versions component by component. Components are split on `.`
/// and compared as integers, with missing ones counting as zero. A suffix
/// after `-` marks a pre-release, which is older than the same version
/// without one; two suffixes compare as strings.
pub fn order(a: []const u8, b: []const u8) std.math.Order {
    const pa = split(a);
    const pb = split(b);

    var ia = std.mem.splitScalar(u8, pa.main, '.');
    var ib = std.mem.splitScalar(u8, pb.main, '.');
    while (true) {
        const ca = ia.next();
        const cb = ib.next();
        if (ca == null and cb == null) break;
        const na = number(ca orelse "0");
        const nb = number(cb orelse "0");
        if (na != nb) return std.math.order(na, nb);
    }

    if (pa.pre == null and pb.pre == null) return .eq;
    if (pa.pre == null) return .gt;
    if (pb.pre == null) return .lt;
    return std.mem.order(u8, pa.pre.?, pb.pre.?);
}

pub fn newer(candidate: []const u8, installed: []const u8) bool {
    return order(candidate, installed) == .gt;
}

const Parts = struct { main: []const u8, pre: ?[]const u8 };

fn split(v: []const u8) Parts {
    const i = std.mem.indexOfScalar(u8, v, '-') orelse return .{ .main = v, .pre = null };
    return .{ .main = v[0..i], .pre = v[i + 1 ..] };
}

fn number(s: []const u8) u64 {
    return std.fmt.parseInt(u64, s, 10) catch 0;
}

/// Extracts the version from a bundle file name of the form
/// `<name>-<version>.yupd`: the part after the first `-` that is followed by
/// a digit.
pub fn fromFileName(name: []const u8) ?[]const u8 {
    const stem = if (std.mem.endsWith(u8, name, ".yupd")) name[0 .. name.len - 5] else return null;
    var i: usize = 0;
    while (i + 1 < stem.len) : (i += 1) {
        if (stem[i] == '-' and std.ascii.isDigit(stem[i + 1])) return stem[i + 1 ..];
    }
    return null;
}

test "order" {
    const expect = std.testing.expect;
    try expect(newer("1.10", "1.9"));
    try expect(order("1.4", "1.4.0") == .eq);
    try expect(newer("1.4.2", "1.4.2-rc1"));
    try expect(newer("1.4.2-rc2", "1.4.2-rc1"));
    try expect(!newer("1.4.2", "1.4.2"));
    try expect(newer("2.0", "1.99.99"));
}

test "fromFileName" {
    try std.testing.expectEqualStrings("1.4.2-rc1", fromFileName("base-image-1.4.2-rc1.yupd").?);
    try std.testing.expect(fromFileName("notes.txt") == null);
}
