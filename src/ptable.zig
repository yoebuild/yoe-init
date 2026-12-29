//! Partition table handling for the target disk. MBR is implemented; GPT is
//! detected and reported as unsupported for now.

const std = @import("std");
const config = @import("config.zig");
const sys = @import("sys.zig");

pub const sector = 512;
const align_bytes = 1 << 20;

pub const Entry = struct {
    type: u8,
    start: u64,
    size: u64,

    pub fn end(e: Entry) u64 {
        return e.start + e.size;
    }
};

pub const Mbr = struct {
    raw: [sector]u8,
    entries: [4]?Entry,

    pub fn count(m: *const Mbr) usize {
        var n: usize = 0;
        for (m.entries) |e| {
            if (e != null) n += 1;
        }
        return n;
    }
};

pub const ReadError = error{ NoTable, GptUnsupported } || sys.Error;

pub fn readMbr(fd: sys.fd_t) ReadError!Mbr {
    var m: Mbr = .{ .raw = @splat(0), .entries = @splat(null) };
    const n = try sys.preadAll(fd, &m.raw, 0);
    if (n != sector or m.raw[510] != 0x55 or m.raw[511] != 0xAA) return error.NoTable;
    for (0..4) |i| {
        const e = m.raw[446 + i * 16 ..][0..16];
        const ptype = e[4];
        const start = std.mem.readInt(u32, e[8..12], .little);
        const sectors = std.mem.readInt(u32, e[12..16], .little);
        if (ptype == 0xEE) return error.GptUnsupported;
        if (ptype == 0 or sectors == 0) continue;
        m.entries[i] = .{ .type = ptype, .start = @as(u64, start) * sector, .size = @as(u64, sectors) * sector };
    }
    return m;
}

fn typeMatches(ptype: u8, fs: []const u8) bool {
    if (std.mem.eql(u8, fs, "vfat")) return ptype == 0x0c or ptype == 0x0b or ptype == 0x0e or ptype == 0x06;
    if (std.mem.eql(u8, fs, "ext4")) return ptype == 0x83;
    return false;
}

fn typeFor(fs: []const u8) u8 {
    return if (std.mem.eql(u8, fs, "vfat")) 0x0c else 0x83;
}

pub const Check = union(enum) {
    /// Every configured partition is present.
    match,
    /// The first `present` partitions match and the rest are missing.
    trailing_missing: usize,
    /// The table does not fit the configuration.
    mismatch,
};

/// Compares the table with the configured layout: partition count, order,
/// and type.
pub fn check(m: *const Mbr, parts: []const config.Partition) Check {
    if (parts.len > 4) return .mismatch;
    var present: usize = 0;
    for (m.entries, 0..) |e, i| {
        if (e == null) {
            // Entries must be contiguous from the first slot.
            for (m.entries[i..]) |rest| {
                if (rest != null) return .mismatch;
            }
            break;
        }
        if (i >= parts.len) return .mismatch;
        if (!typeMatches(e.?.type, parts[i].fs)) return .mismatch;
        present += 1;
    }
    if (present == parts.len) return .match;
    if (present == 0) return .mismatch;
    return .{ .trailing_missing = present };
}

pub const CreateError = error{ NoRoom, InvalidSize } || sys.Error;

/// Adds the configured partitions from index `present` on, in the free space
/// after the last existing one, and writes the table. The caller asks the
/// kernel to read the table again.
pub fn createTrailing(
    fd: sys.fd_t,
    m: *Mbr,
    parts: []const config.Partition,
    present: usize,
    disk_size: u64,
) CreateError!void {
    // MBR addresses sectors with 32 bits.
    const limit = @min(disk_size, @as(u64, std.math.maxInt(u32)) * sector);
    var next = std.mem.alignForward(u64, m.entries[present - 1].?.end(), align_bytes);
    for (parts[present..], present..) |p, i| {
        const want = p.sizeBytes() catch return error.InvalidSize;
        const size = want orelse std.mem.alignBackward(u64, limit -| next, align_bytes);
        if (size == 0 or next + size > limit) return error.NoRoom;
        m.entries[i] = .{ .type = typeFor(p.fs), .start = next, .size = size };
        const e = m.raw[446 + i * 16 ..][0..16];
        @memset(e, 0);
        // CHS fields are unused by Linux; mark them as out of range.
        @memcpy(e[1..4], &[_]u8{ 0xFE, 0xFF, 0xFF });
        e[4] = typeFor(p.fs);
        @memcpy(e[5..8], &[_]u8{ 0xFE, 0xFF, 0xFF });
        std.mem.writeInt(u32, e[8..12], @intCast(next / sector), .little);
        std.mem.writeInt(u32, e[12..16], @intCast(size / sector), .little);
        next = std.mem.alignForward(u64, next + size, align_bytes);
    }
    try sys.pwriteAll(fd, &m.raw, 0);
    try sys.fsync(fd);
}

/// Asks the kernel to read the partition table again (`BLKRRPART`).
pub fn reread(fd: sys.fd_t) sys.Error!void {
    _ = try sys.check(std.os.linux.ioctl(fd, 0x125F, 0));
}

const test_parts = [_]config.Partition{
    .{ .label = "boot", .size = "64M", .fs = "vfat", .role = "boot" },
    .{ .label = "rootfs", .size = "128M", .fs = "ext4", .role = "rootfs" },
    .{ .label = "data", .size = "fill", .fs = "ext4", .role = "data" },
};

fn testMbr(types: []const u8) Mbr {
    var m: Mbr = .{ .raw = @splat(0), .entries = @splat(null) };
    var start: u64 = align_bytes;
    for (types, 0..) |t, i| {
        m.entries[i] = .{ .type = t, .start = start, .size = 64 << 20 };
        start += 64 << 20;
    }
    return m;
}

test "check" {
    var m = testMbr(&.{ 0x0c, 0x83, 0x83 });
    try std.testing.expect(check(&m, &test_parts) == .match);
    m = testMbr(&.{ 0x0c, 0x83 });
    try std.testing.expectEqual(Check{ .trailing_missing = 2 }, check(&m, &test_parts));
    m = testMbr(&.{ 0x83, 0x83 });
    try std.testing.expect(check(&m, &test_parts) == .mismatch);
    m = testMbr(&.{});
    try std.testing.expect(check(&m, &test_parts) == .mismatch);
}
