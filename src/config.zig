//! Machine configuration, read from `/etc/yoe-init.json`.

const std = @import("std");

pub const path = "/etc/yoe-init.json";

pub const Partition = struct {
    label: []const u8,
    size: []const u8,
    fs: []const u8,
    role: []const u8 = "",

    /// Size in bytes, or null for `fill`.
    pub fn sizeBytes(p: Partition) !?u64 {
        return parseSize(p.size);
    }
};

pub const Disk = struct {
    match: []const u8,
    wait_s: u32 = 10,
    table: []const u8,
    layout: []const u8,
    data_on_failure: []const u8 = "format",
    partitions: []const Partition,
};

pub const Update = struct {
    search: []const []const u8 = &.{ "removable", "data" },
    media_wait_s: u32 = 5,
    media_settle_ms: u32 = 500,
    preverify: bool = true,
    overlay: []const u8 = "reset",
    wait_for_removal_s: u32 = 60,
};

pub const Watchdog = struct {
    device: []const u8,
    timeout_s: u32 = 60,
};

pub const Splash = struct {
    enabled: bool = true,
    background: []const u8 = "#000000",
    rotation: u32 = 0,
    display_wait_s: u32 = 2,
    min_s: u32 = 0,
};

pub const Config = struct {
    machine: []const u8,
    console: ?[]const u8 = null,
    disk: Disk,
    update: Update = .{},
    watchdog: ?Watchdog = null,
    splash: Splash = .{},

    /// Index of the one partition with `role`.
    pub fn roleIndex(c: Config, role: []const u8) ?usize {
        for (c.disk.partitions, 0..) |p, i| {
            if (std.mem.eql(u8, p.role, role)) return i;
        }
        return null;
    }

    pub fn labelIndex(c: Config, label: []const u8) ?usize {
        for (c.disk.partitions, 0..) |p, i| {
            if (std.mem.eql(u8, p.label, label)) return i;
        }
        return null;
    }

    pub fn searches(c: Config, where: []const u8) bool {
        for (c.update.search) |s| {
            if (std.mem.eql(u8, s, where)) return true;
        }
        return false;
    }
};

pub const ParseError = error{InvalidConfig};

/// Parses and validates a configuration. Strings point into `arena` memory.
pub fn parse(arena: std.mem.Allocator, text: []const u8) ParseError!Config {
    const c = std.json.parseFromSliceLeaky(Config, arena, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return error.InvalidConfig;

    for ([_][]const u8{ "boot", "rootfs", "data" }) |role| {
        var count: usize = 0;
        for (c.disk.partitions) |p| {
            if (std.mem.eql(u8, p.role, role)) count += 1;
        }
        if (count != 1) return error.InvalidConfig;
    }
    for (c.disk.partitions, 0..) |p, i| {
        const size = parseSize(p.size) catch return error.InvalidConfig;
        if (size == null and i != c.disk.partitions.len - 1) return error.InvalidConfig;
    }
    return c;
}

/// Parses `64M`, `2G`, `512K`, or a plain byte count. `fill` gives null.
pub fn parseSize(s: []const u8) !?u64 {
    if (std.mem.eql(u8, s, "fill")) return null;
    if (s.len == 0) return error.InvalidSize;
    const shift: u6 = switch (s[s.len - 1]) {
        'K' => 10,
        'M' => 20,
        'G' => 30,
        else => 0,
    };
    const digits = if (shift == 0) s else s[0 .. s.len - 1];
    const n = std.fmt.parseInt(u64, digits, 10) catch return error.InvalidSize;
    return n << shift;
}

test "parseSize" {
    try std.testing.expectEqual(@as(?u64, 64 << 20), try parseSize("64M"));
    try std.testing.expectEqual(@as(?u64, 2 << 30), try parseSize("2G"));
    try std.testing.expectEqual(@as(?u64, null), try parseSize("fill"));
    try std.testing.expectError(error.InvalidSize, parseSize("big"));
}

test "parse" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const c = try parse(arena.allocator(),
        \\{"machine":"m","disk":{"match":"vda","table":"mbr","layout":"x",
        \\ "partitions":[
        \\  {"label":"boot","size":"64M","fs":"vfat","role":"boot"},
        \\  {"label":"rootfs","size":"1G","fs":"ext4","role":"rootfs"},
        \\  {"label":"data","size":"fill","fs":"ext4","role":"data"}]}}
    );
    try std.testing.expectEqualStrings("m", c.machine);
    try std.testing.expectEqual(@as(?usize, 2), c.roleIndex("data"));
    try std.testing.expect(c.update.preverify);
    try std.testing.expect(c.searches("removable"));
}
