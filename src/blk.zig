//! Block device discovery through sysfs, and filesystem detection.

const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");

pub const Name = struct {
    buf: [32]u8 = undefined,
    len: usize = 0,

    pub fn init(s: []const u8) Name {
        var n: Name = .{};
        n.len = @min(s.len, n.buf.len);
        @memcpy(n.buf[0..n.len], s[0..n.len]);
        return n;
    }

    pub fn str(n: *const Name) []const u8 {
        return n.buf[0..n.len];
    }
};

fn isVirtual(name: []const u8) bool {
    for ([_][]const u8{ "loop", "ram", "zram", "dm-", "md", "nbd", "sr", "fd" }) |p| {
        if (std.mem.startsWith(u8, name, p)) return true;
    }
    return false;
}

/// Lists whole disks (not partitions) that have a non-zero size.
pub fn listDisks(gpa: std.mem.Allocator) ![]Name {
    var list: std.ArrayList(Name) = .empty;
    errdefer list.deinit(gpa);
    var dir = try sys.Dir.open("/sys/class/block");
    defer dir.deinit();
    var pbuf: sys.PathBuf = undefined;
    while (try dir.next()) |e| {
        if (isVirtual(e.name)) continue;
        if (sys.exists(sys.path(&pbuf, "/sys/class/block/{s}/partition", .{e.name}))) continue;
        if ((sizeBytes(e.name) catch 0) == 0) continue;
        try list.append(gpa, .init(e.name));
    }
    std.mem.sort(Name, list.items, {}, struct {
        fn lt(_: void, a: Name, b: Name) bool {
            return std.mem.lessThan(u8, a.str(), b.str());
        }
    }.lt);
    return list.toOwnedSlice(gpa);
}

/// True when `match` equals the device name or is part of its sysfs path.
pub fn matches(name: []const u8, match: []const u8) bool {
    if (std.mem.eql(u8, name, match)) return true;
    var pbuf: sys.PathBuf = undefined;
    var link: [512]u8 = undefined;
    const p = sys.path(&pbuf, "/sys/class/block/{s}", .{name});
    const n = sys.check(linux.readlink(p.ptr, &link, link.len)) catch return false;
    return std.mem.indexOf(u8, link[0..n], match) != null;
}

/// Size of a disk or partition in bytes.
pub fn sizeBytes(name: []const u8) !u64 {
    var pbuf: sys.PathBuf = undefined;
    var buf: [32]u8 = undefined;
    const text = try sys.readSmall(sys.path(&pbuf, "/sys/class/block/{s}/size", .{name}), &buf);
    return (try std.fmt.parseInt(u64, text, 10)) * 512;
}

/// Kernel name of partition `number` (1-based) on `disk`: `vda1`, `sda1`,
/// `mmcblk0p1`, `nvme0n1p1`.
pub fn partName(disk: []const u8, number: usize) Name {
    var n: Name = .{};
    const sep = if (disk.len > 0 and std.ascii.isDigit(disk[disk.len - 1])) "p" else "";
    const s = std.fmt.bufPrint(&n.buf, "{s}{s}{d}", .{ disk, sep, number }) catch unreachable;
    n.len = s.len;
    return n;
}

/// Lists the partitions the kernel knows on `disk`. A disk without a
/// partition table gives an empty list.
pub fn listParts(gpa: std.mem.Allocator, disk: []const u8) ![]Name {
    var list: std.ArrayList(Name) = .empty;
    errdefer list.deinit(gpa);
    var pbuf: sys.PathBuf = undefined;
    var dir = try sys.Dir.open(sys.path(&pbuf, "/sys/class/block/{s}", .{disk}));
    defer dir.deinit();
    var pbuf2: sys.PathBuf = undefined;
    while (try dir.next()) |e| {
        if (!std.mem.startsWith(u8, e.name, disk)) continue;
        if (!sys.exists(sys.path(&pbuf2, "/sys/class/block/{s}/partition", .{e.name}))) continue;
        try list.append(gpa, .init(e.name));
    }
    return list.toOwnedSlice(gpa);
}

/// Waits for `/dev/<name>` to appear.
pub fn waitDev(name: []const u8, timeout_ms: u64) bool {
    var pbuf: sys.PathBuf = undefined;
    const p = sys.path(&pbuf, "/dev/{s}", .{name});
    const deadline = sys.nowMs() + timeout_ms;
    while (true) {
        if (sys.exists(p)) return true;
        if (sys.nowMs() >= deadline) return false;
        sys.waitMs(50);
    }
}

/// Waits until a disk that has just appeared can be read and the kernel has
/// listed its partitions. The block device shows up in sysfs a little before
/// either is true. Returns false when the disk holds no medium or does not
/// become readable.
pub fn waitReady(arena: std.mem.Allocator, disk: []const u8, timeout_ms: u64) bool {
    var pbuf: sys.PathBuf = undefined;
    const dev = sys.path(&pbuf, "/dev/{s}", .{disk});
    const deadline = sys.nowMs() + timeout_ms;
    while (true) {
        if (sys.openRead(dev)) |fd| {
            defer sys.close(fd);
            var first: [512]u8 = @splat(0);
            const n = sys.preadAll(fd, &first, 0) catch 0;
            // A partition table with no partitions listed yet: the kernel
            // is still reading it.
            const has_table = n == first.len and first[510] == 0x55 and first[511] == 0xAA and
                probeBytes(&first) == .unknown and !std.mem.allEqual(u8, first[446..510], 0);
            if (!has_table) return true;
            const parts = listParts(arena, disk) catch return true;
            if (parts.len > 0) return true;
        } else |_| {
            // An empty card reader.
            if (sys.last_errno == .NOMEDIUM) return false;
        }
        if (sys.nowMs() >= deadline) return false;
        sys.waitMs(20);
    }
}

/// True while removable media may still be enumerating: a USB port that has
/// detected a device which is not configured yet, or a USB mass-storage
/// interface whose block device has not appeared.
pub fn mediaPending() bool {
    return usbPending() catch false;
}

/// True when the unit has a USB host controller.
pub fn hasUsbHost() bool {
    return sys.exists("/sys/bus/usb/devices/usb1");
}

fn usbPending() !bool {
    var dir = sys.Dir.open("/sys/bus/usb/devices") catch return false;
    defer dir.deinit();
    var pbuf: sys.PathBuf = undefined;
    var buf: [8]u8 = undefined;
    while (try dir.next()) |e| {
        // Interfaces are named `<bus>-<port>:<config>.<interface>`.
        if (std.mem.indexOfScalar(u8, e.name, ':') == null) continue;
        var root: sys.PathBuf = undefined;
        const intf = sys.path(&root, "/sys/bus/usb/devices/{s}", .{e.name});
        const class = sys.readSmall(sys.path(&pbuf, "{s}/bInterfaceClass", .{intf}), &buf) catch continue;
        if (std.mem.eql(u8, class, "08") and !hasBlockDir(intf, 0)) return true;
        if (std.mem.eql(u8, class, "09") and hubPortBusy(intf)) return true;
    }
    return false;
}

/// A hub interface holds one `<hub>-port<N>` directory per port, each with a
/// `state` attribute. A port between "not attached" and "configured" has a
/// device that is still being set up.
fn hubPortBusy(intf: [:0]const u8) bool {
    var dir = sys.Dir.open(intf) catch return false;
    defer dir.deinit();
    var pbuf: sys.PathBuf = undefined;
    var buf: [32]u8 = undefined;
    while (dir.next() catch null) |e| {
        if (std.mem.indexOf(u8, e.name, "-port") == null) continue;
        const state = sys.readSmall(sys.path(&pbuf, "{s}/{s}/state", .{ intf, e.name }), &buf) catch continue;
        if (std.mem.eql(u8, state, "not attached")) continue;
        if (std.mem.eql(u8, state, "configured")) continue;
        if (std.mem.eql(u8, state, "suspended")) continue;
        return true;
    }
    return false;
}

/// Looks for a `block` directory below a USB interface: it sits at
/// `host*/target*/<h:c:t:l>/block`.
fn hasBlockDir(p: [:0]const u8, depth: usize) bool {
    if (depth > 3) return false;
    var dir = sys.Dir.open(p) catch return false;
    defer dir.deinit();
    while (dir.next() catch null) |e| {
        if (e.kind != linux.DT.DIR) continue;
        if (std.mem.eql(u8, e.name, "block")) return true;
        const descend = std.mem.startsWith(u8, e.name, "host") or
            std.mem.startsWith(u8, e.name, "target") or
            std.mem.indexOfScalar(u8, e.name, ':') != null;
        if (!descend) continue;
        var sub: sys.PathBuf = undefined;
        if (hasBlockDir(sys.path(&sub, "{s}/{s}", .{ p, e.name }), depth + 1)) return true;
    }
    return false;
}

pub const Fs = enum {
    ext4,
    vfat,
    exfat,
    unknown,

    pub fn mountType(fs: Fs) ?[:0]const u8 {
        return switch (fs) {
            .ext4 => "ext4",
            .vfat => "vfat",
            .exfat => "exfat",
            .unknown => null,
        };
    }
};

/// Identifies the filesystem on a device from its superblock.
pub fn probeFs(dev: [:0]const u8) Fs {
    const fd = sys.openRead(dev) catch return .unknown;
    defer sys.close(fd);
    var sb: [2048]u8 = @splat(0);
    const n = sys.preadAll(fd, &sb, 0) catch return .unknown;
    return probeBytes(sb[0..n]);
}

pub fn probeBytes(sb: []const u8) Fs {
    if (sb.len >= 1082 and sb[1080] == 0x53 and sb[1081] == 0xEF) return .ext4;
    if (sb.len >= 512) {
        if (std.mem.eql(u8, sb[3..11], "EXFAT   ")) return .exfat;
        if (sb[510] == 0x55 and sb[511] == 0xAA) {
            if (std.mem.eql(u8, sb[82..85], "FAT") or std.mem.eql(u8, sb[54..57], "FAT")) return .vfat;
        }
    }
    return .unknown;
}

test "partName" {
    try std.testing.expectEqualStrings("vda2", partName("vda", 2).str());
    try std.testing.expectEqualStrings("mmcblk0p1", partName("mmcblk0", 1).str());
}

test "probeBytes" {
    var sb: [2048]u8 = @splat(0);
    try std.testing.expectEqual(Fs.unknown, probeBytes(&sb));
    sb[1080] = 0x53;
    sb[1081] = 0xEF;
    try std.testing.expectEqual(Fs.ext4, probeBytes(&sb));
    sb[1080] = 0;
    sb[510] = 0x55;
    sb[511] = 0xAA;
    @memcpy(sb[82..87], "FAT32");
    try std.testing.expectEqual(Fs.vfat, probeBytes(&sb));
}
