//! Partition tables on the target disk: reading, comparing with the
//! configured layout, and writing. Both MBR and GPT are handled here so the
//! initramfs needs no partitioning tool.

const std = @import("std");
const config = @import("config.zig");
const sys = @import("sys.zig");

pub const sector = 512;
const align_bytes = 1 << 20;

pub const Kind = enum {
    mbr,
    gpt,

    pub fn parse(s: []const u8) ?Kind {
        if (std.mem.eql(u8, s, "mbr")) return .mbr;
        if (std.mem.eql(u8, s, "gpt")) return .gpt;
        return null;
    }
};

/// MBR has four primary slots; a GPT here is limited to the same small
/// number yoe machines use.
pub const max_parts = 16;

const gpt_entries = 128;
const gpt_entry_len = 128;
const gpt_table_sectors = gpt_entries * gpt_entry_len / sector;
const gpt_header_len = 92;
const gpt_name_units = 36;

pub const Part = struct {
    start: u64,
    size: u64,
    /// MBR partition type.
    mbr_type: u8 = 0,
    /// GPT entry as stored on disk, so fields yoe-init does not interpret
    /// (unique GUID, attributes) survive a rewrite.
    gpt_raw: [gpt_entry_len]u8 = @splat(0),

    pub fn end(p: Part) u64 {
        return p.start + p.size;
    }

    /// GPT partition name as ASCII. Other characters read as `?`.
    pub fn name(p: *const Part, buf: *[gpt_name_units]u8) []const u8 {
        var n: usize = 0;
        while (n < gpt_name_units) : (n += 1) {
            const unit = std.mem.readInt(u16, p.gpt_raw[56 + n * 2 ..][0..2], .little);
            if (unit == 0) break;
            buf[n] = if (unit < 0x80) @intCast(unit) else '?';
        }
        return buf[0..n];
    }
};

pub const Table = struct {
    kind: Kind,
    disk_size: u64,
    parts: [max_parts]?Part = @splat(null),
    /// First sector of the disk: boot code and, for MBR, the table.
    sector0: [sector]u8 = @splat(0),
    disk_guid: [16]u8 = @splat(0),
    /// The table on disk needs rewriting even when no partition changes: the
    /// primary GPT was restored from the backup.
    dirty: bool = false,

    pub fn count(t: *const Table) usize {
        var n: usize = 0;
        for (t.parts) |p| {
            if (p != null) n += 1;
        }
        return n;
    }

    /// End of the space partitions may use.
    fn limit(t: *const Table) u64 {
        return switch (t.kind) {
            // MBR addresses sectors with 32 bits.
            .mbr => @min(t.disk_size, @as(u64, std.math.maxInt(u32)) * sector),
            // The backup entries and header occupy the last sectors.
            .gpt => t.disk_size -| (gpt_table_sectors + 1) * sector,
        };
    }
};

pub const ReadError = error{
    /// The disk has no partition table of any kind.
    NoTable,
    /// The disk has a table of the other kind, or one yoe-init cannot use.
    Foreign,
} || sys.Error;

/// Reads the table of the configured kind.
pub fn read(fd: sys.fd_t, kind: Kind, disk_size: u64) ReadError!Table {
    var t: Table = .{ .kind = kind, .disk_size = disk_size };
    const n = try sys.preadAll(fd, &t.sector0, 0);
    const has_mbr = n == sector and t.sector0[510] == 0x55 and t.sector0[511] == 0xAA;

    var protective = false;
    if (has_mbr) {
        for (0..4) |i| {
            if (t.sector0[446 + i * 16 + 4] == 0xEE) protective = true;
        }
    }

    switch (kind) {
        .mbr => {
            if (!has_mbr) return error.NoTable;
            if (protective) return error.Foreign;
            for (0..4) |i| {
                const e = t.sector0[446 + i * 16 ..][0..16];
                const sectors = std.mem.readInt(u32, e[12..16], .little);
                if (e[4] == 0 or sectors == 0) continue;
                t.parts[i] = .{
                    .start = @as(u64, std.mem.readInt(u32, e[8..12], .little)) * sector,
                    .size = @as(u64, sectors) * sector,
                    .mbr_type = e[4],
                };
            }
            return t;
        },
        .gpt => {
            if (readGpt(fd, &t, sector)) return t else |_| {}
            // A damaged primary is restored from the backup at the end of
            // the disk.
            if (disk_size >= 2 * sector) {
                if (readGpt(fd, &t, disk_size - sector)) {
                    t.dirty = true;
                    return t;
                } else |_| {}
            }
            if (!has_mbr) return error.NoTable;
            return error.Foreign;
        },
    }
}

const GptError = error{Invalid} || sys.Error;

fn readGpt(fd: sys.fd_t, t: *Table, header_offset: u64) GptError!void {
    var h: [sector]u8 = undefined;
    if (try sys.preadAll(fd, &h, header_offset) != sector) return error.Invalid;
    if (!std.mem.eql(u8, h[0..8], "EFI PART")) return error.Invalid;
    const hlen = std.mem.readInt(u32, h[12..16], .little);
    if (hlen < gpt_header_len or hlen > sector) return error.Invalid;
    const want_crc = std.mem.readInt(u32, h[16..20], .little);
    @memset(h[16..20], 0);
    if (std.hash.Crc32.hash(h[0..hlen]) != want_crc) return error.Invalid;

    const entries_lba = std.mem.readInt(u64, h[72..80], .little);
    const num = std.mem.readInt(u32, h[80..84], .little);
    const elen = std.mem.readInt(u32, h[84..88], .little);
    if (elen != gpt_entry_len or num == 0 or num > gpt_entries) return error.Invalid;

    var raw: [gpt_entries * gpt_entry_len]u8 = undefined;
    const table = raw[0 .. num * elen];
    if (try sys.preadAll(fd, table, entries_lba * sector) != table.len) return error.Invalid;
    if (std.hash.Crc32.hash(table) != std.mem.readInt(u32, h[88..92], .little)) return error.Invalid;

    t.parts = @splat(null);
    t.disk_guid = h[56..72].*;
    for (0..num) |i| {
        const e = table[i * elen ..][0..gpt_entry_len];
        if (std.mem.allEqual(u8, e[0..16], 0)) continue;
        // A used entry beyond what yoe-init tracks makes the table foreign.
        if (i >= max_parts) return error.Invalid;
        const first = std.mem.readInt(u64, e[32..40], .little);
        const last = std.mem.readInt(u64, e[40..48], .little);
        if (last < first) return error.Invalid;
        t.parts[i] = .{
            .start = first * sector,
            .size = (last - first + 1) * sector,
            .gpt_raw = e.*,
        };
    }
}

fn mbrTypeMatches(ptype: u8, fs: []const u8) bool {
    if (std.mem.eql(u8, fs, "vfat")) return ptype == 0x0c or ptype == 0x0b or ptype == 0x0e or ptype == 0x06;
    if (std.mem.eql(u8, fs, "ext4")) return ptype == 0x83;
    return false;
}

fn mbrTypeFor(fs: []const u8) u8 {
    return if (std.mem.eql(u8, fs, "vfat")) 0x0c else 0x83;
}

// Type GUIDs in their on-disk byte order.
const guid_linux = [16]u8{ 0xAF, 0x3D, 0xC6, 0x0F, 0x83, 0x84, 0x72, 0x47, 0x8E, 0x79, 0x3D, 0x69, 0xD8, 0x47, 0x7D, 0xE4 };
const guid_esp = [16]u8{ 0x28, 0x73, 0x2A, 0xC1, 0x1F, 0xF8, 0xD2, 0x11, 0xBA, 0x4B, 0x00, 0xA0, 0xC9, 0x3E, 0xC9, 0x3B };
const guid_basic_data = [16]u8{ 0xA2, 0xA0, 0xD0, 0xEB, 0xE5, 0xB9, 0x33, 0x44, 0x87, 0xC0, 0x68, 0xB6, 0xB7, 0x26, 0x99, 0xC7 };

fn gptTypeFor(p: config.Partition) [16]u8 {
    if (!std.mem.eql(u8, p.fs, "vfat")) return guid_linux;
    return if (std.mem.eql(u8, p.role, "boot")) guid_esp else guid_basic_data;
}

pub const Check = union(enum) {
    /// Every configured partition is present.
    match,
    /// The first `present` partitions match and the rest are missing.
    trailing_missing: usize,
    /// The table does not fit the configuration.
    mismatch,
};

/// Compares the table with the configured layout: partition count and order,
/// and each partition's type (MBR) or name (GPT).
pub fn check(t: *const Table, parts: []const config.Partition) Check {
    const slots: usize = if (t.kind == .mbr) 4 else max_parts;
    if (parts.len > slots) return .mismatch;
    var present: usize = 0;
    for (t.parts[0..slots], 0..) |maybe, i| {
        const p = maybe orelse {
            // Entries must be contiguous from the first slot.
            for (t.parts[i..]) |rest| {
                if (rest != null) return .mismatch;
            }
            break;
        };
        if (i >= parts.len) return .mismatch;
        switch (t.kind) {
            .mbr => if (!mbrTypeMatches(p.mbr_type, parts[i].fs)) return .mismatch,
            .gpt => {
                var buf: [gpt_name_units]u8 = undefined;
                if (!std.mem.eql(u8, p.name(&buf), parts[i].label)) return .mismatch;
            },
        }
        present += 1;
    }
    if (present == parts.len) return .match;
    if (present == 0) return .mismatch;
    return .{ .trailing_missing = present };
}

pub const CreateError = error{ NoRoom, InvalidSize };

/// A table with no partitions, for a disk that is provisioned from scratch.
pub fn empty(kind: Kind, disk_size: u64) Table {
    var t: Table = .{ .kind = kind, .disk_size = disk_size };
    sys.random(&t.disk_guid);
    setGuidVersion(&t.disk_guid);
    return t;
}

/// Adds the configured partitions from index `present` on, in the free space
/// after the last existing one. Nothing is written until `write`.
pub fn add(t: *Table, parts: []const config.Partition, present: usize) CreateError!void {
    const limit = std.mem.alignBackward(u64, t.limit(), align_bytes);
    var next: u64 = if (present == 0) align_bytes else std.mem.alignForward(u64, t.parts[present - 1].?.end(), align_bytes);
    for (parts[present..], present..) |p, i| {
        const want = p.sizeBytes() catch return error.InvalidSize;
        const size = want orelse limit -| next;
        if (size == 0 or next + size > limit) return error.NoRoom;
        var part: Part = .{ .start = next, .size = size, .mbr_type = mbrTypeFor(p.fs) };
        if (t.kind == .gpt) {
            const e = &part.gpt_raw;
            e[0..16].* = gptTypeFor(p);
            sys.random(e[16..32]);
            setGuidVersion(e[16..32]);
            std.mem.writeInt(u64, e[32..40], next / sector, .little);
            std.mem.writeInt(u64, e[40..48], (next + size) / sector - 1, .little);
            if (p.label.len > gpt_name_units) return error.InvalidSize;
            for (p.label, 0..) |c, n| std.mem.writeInt(u16, e[56 + n * 2 ..][0..2], c, .little);
        }
        t.parts[i] = part;
        next = std.mem.alignForward(u64, next + size, align_bytes);
    }
}

fn setGuidVersion(g: *[16]u8) void {
    // Random (version 4) GUID, in the mixed-endian layout GPT stores.
    g[7] = (g[7] & 0x0F) | 0x40;
    g[8] = (g[8] & 0x3F) | 0x80;
}

fn writeMbrEntry(e: *[16]u8, ptype: u8, start: u64, size: u64, active: bool) void {
    @memset(e, 0);
    e[0] = if (active) 0x80 else 0;
    // CHS fields are unused by Linux; mark them as out of range.
    @memcpy(e[1..4], &[_]u8{ 0xFE, 0xFF, 0xFF });
    e[4] = ptype;
    @memcpy(e[5..8], &[_]u8{ 0xFE, 0xFF, 0xFF });
    std.mem.writeInt(u32, e[8..12], @intCast(@min(start / sector, std.math.maxInt(u32))), .little);
    std.mem.writeInt(u32, e[12..16], @intCast(@min(size / sector, std.math.maxInt(u32))), .little);
}

/// Writes the table. `active` is the index of the partition to mark
/// bootable in an MBR, kept as it is when null. For GPT this also places the
/// backup table at the end of the disk, which moves it there when a disk
/// image was written to a larger disk.
pub fn write(t: *Table, fd: sys.fd_t, active: ?usize) sys.Error!void {
    switch (t.kind) {
        .mbr => {
            for (0..4) |i| {
                const e = t.sector0[446 + i * 16 ..][0..16];
                const was_active = e[0] == 0x80;
                if (t.parts[i]) |p| {
                    writeMbrEntry(e, p.mbr_type, p.start, p.size, if (active) |a| a == i else was_active);
                } else {
                    @memset(e, 0);
                }
            }
            t.sector0[510] = 0x55;
            t.sector0[511] = 0xAA;
            try sys.pwriteAll(fd, &t.sector0, 0);
        },
        .gpt => {
            const last_lba = t.disk_size / sector - 1;
            var entries: [gpt_entries * gpt_entry_len]u8 = @splat(0);
            for (t.parts, 0..) |maybe, i| {
                if (maybe) |p| entries[i * gpt_entry_len ..][0..gpt_entry_len].* = p.gpt_raw;
            }
            const entries_crc = std.hash.Crc32.hash(&entries);

            // The backup goes first: if power is lost before the primary is
            // written, the old primary still describes the disk.
            const backup_entries_lba = last_lba - gpt_table_sectors;
            try sys.pwriteAll(fd, &entries, backup_entries_lba * sector);
            try sys.pwriteAll(fd, &gptHeader(t, last_lba, 1, backup_entries_lba, entries_crc), last_lba * sector);
            try sys.fsync(fd);

            // Protective MBR: one entry covering the disk.
            @memset(t.sector0[446..510], 0);
            writeMbrEntry(t.sector0[446..462], 0xEE, sector, t.disk_size - sector, false);
            t.sector0[447..450].* = .{ 0x00, 0x02, 0x00 };
            t.sector0[510] = 0x55;
            t.sector0[511] = 0xAA;
            try sys.pwriteAll(fd, &t.sector0, 0);
            try sys.pwriteAll(fd, &entries, 2 * sector);
            try sys.pwriteAll(fd, &gptHeader(t, 1, last_lba, 2, entries_crc), sector);
        },
    }
    try sys.fsync(fd);
    t.dirty = false;
}

fn gptHeader(t: *const Table, my_lba: u64, alt_lba: u64, entries_lba: u64, entries_crc: u32) [sector]u8 {
    var h: [sector]u8 = @splat(0);
    h[0..8].* = "EFI PART".*;
    std.mem.writeInt(u32, h[8..12], 0x00010000, .little);
    std.mem.writeInt(u32, h[12..16], gpt_header_len, .little);
    std.mem.writeInt(u64, h[24..32], my_lba, .little);
    std.mem.writeInt(u64, h[32..40], alt_lba, .little);
    std.mem.writeInt(u64, h[40..48], 2 + gpt_table_sectors, .little);
    std.mem.writeInt(u64, h[48..56], t.disk_size / sector - gpt_table_sectors - 2, .little);
    h[56..72].* = t.disk_guid;
    std.mem.writeInt(u64, h[72..80], entries_lba, .little);
    std.mem.writeInt(u32, h[80..84], gpt_entries, .little);
    std.mem.writeInt(u32, h[84..88], gpt_entry_len, .little);
    std.mem.writeInt(u32, h[88..92], entries_crc, .little);
    std.mem.writeInt(u32, h[16..20], std.hash.Crc32.hash(h[0..gpt_header_len]), .little);
    return h;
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

const test_disk = 512 << 20;

fn testFile() !sys.fd_t {
    const linux = std.os.linux;
    const fd: sys.fd_t = @intCast(try sys.check(linux.memfd_create("ptable-test", 0)));
    _ = try sys.check(linux.ftruncate(fd, test_disk));
    return fd;
}

test "mbr: create, read back, and add trailing partitions" {
    const fd = try testFile();
    defer sys.close(fd);
    try std.testing.expectError(error.NoTable, read(fd, .mbr, test_disk));

    // An image with boot and rootfs only, as yoe builds it.
    var t = empty(.mbr, test_disk);
    try add(&t, test_parts[0..2], 0);
    try write(&t, fd, 0);

    var got = try read(fd, .mbr, test_disk);
    try std.testing.expectEqual(Check{ .trailing_missing = 2 }, check(&got, &test_parts));
    try std.testing.expectEqual(@as(u8, 0x80), got.sector0[446]);
    try std.testing.expectEqual(@as(u64, 1 << 20), got.parts[0].?.start);
    try std.testing.expectEqual(@as(u64, 64 << 20), got.parts[0].?.size);

    try add(&got, &test_parts, 2);
    try write(&got, fd, null);
    got = try read(fd, .mbr, test_disk);
    try std.testing.expect(check(&got, &test_parts) == .match);
    // The boot flag survives a rewrite, and data fills the disk.
    try std.testing.expectEqual(@as(u8, 0x80), got.sector0[446]);
    try std.testing.expectEqual(@as(u64, test_disk), got.parts[2].?.end());

    // A different order of types does not match.
    const swapped = [_]config.Partition{ test_parts[1], test_parts[0], test_parts[2] };
    try std.testing.expect(check(&got, &swapped) == .mismatch);
    try std.testing.expectError(error.Foreign, read(fd, .gpt, test_disk));
}

test "gpt: create, read back, and add trailing partitions" {
    const fd = try testFile();
    defer sys.close(fd);
    try std.testing.expectError(error.NoTable, read(fd, .gpt, test_disk));

    var t = empty(.gpt, test_disk);
    try add(&t, test_parts[0..2], 0);
    try write(&t, fd, null);

    var got = try read(fd, .gpt, test_disk);
    try std.testing.expect(!got.dirty);
    try std.testing.expectEqual(Check{ .trailing_missing = 2 }, check(&got, &test_parts));
    var buf: [gpt_name_units]u8 = undefined;
    try std.testing.expectEqualStrings("rootfs", got.parts[1].?.name(&buf));
    try std.testing.expectEqualSlices(u8, &t.disk_guid, &got.disk_guid);
    try std.testing.expectError(error.Foreign, read(fd, .mbr, test_disk));

    try add(&got, &test_parts, 2);
    try write(&got, fd, null);
    got = try read(fd, .gpt, test_disk);
    try std.testing.expect(check(&got, &test_parts) == .match);
    // Data ends on a 1 MiB boundary ahead of the backup table.
    const data = got.parts[2].?;
    try std.testing.expect(data.end() <= test_disk - (gpt_table_sectors + 1) * sector);
    try std.testing.expect(data.end() > test_disk - (2 << 20));

    // GPT compares names, so a renamed partition does not match.
    var renamed = test_parts;
    renamed[1].label = "system";
    try std.testing.expect(check(&got, &renamed) == .mismatch);
}

test "gpt: a damaged primary is read from the backup" {
    const fd = try testFile();
    defer sys.close(fd);
    var t = empty(.gpt, test_disk);
    try add(&t, &test_parts, 0);
    try write(&t, fd, null);

    const zeros: [sector]u8 = @splat(0);
    try sys.pwriteAll(fd, &zeros, sector);
    var got = try read(fd, .gpt, test_disk);
    try std.testing.expect(got.dirty);
    try std.testing.expect(check(&got, &test_parts) == .match);

    try write(&got, fd, null);
    got = try read(fd, .gpt, test_disk);
    try std.testing.expect(!got.dirty);
}

test "gpt: an image written to a larger disk grows into it" {
    const fd = try testFile();
    defer sys.close(fd);
    // The image was 256 MiB; its backup table sits where the image ended.
    var image = empty(.gpt, 256 << 20);
    try add(&image, test_parts[0..2], 0);
    try write(&image, fd, null);

    var got = try read(fd, .gpt, test_disk);
    try std.testing.expectEqual(Check{ .trailing_missing = 2 }, check(&got, &test_parts));
    try add(&got, &test_parts, 2);
    try write(&got, fd, null);

    got = try read(fd, .gpt, test_disk);
    try std.testing.expect(check(&got, &test_parts) == .match);
    try std.testing.expect(got.parts[2].?.size > 200 << 20);
}

test "a partition that does not fit is refused" {
    var t = empty(.mbr, 100 << 20);
    try std.testing.expectError(error.NoRoom, add(&t, &test_parts, 0));
}
