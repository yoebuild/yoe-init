//! Update bundles (`.yupd`): a ustar archive whose first entry is
//! `manifest.json`, followed by the images the manifest describes.

const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
const zstd = std.compress.zstd;
const config = @import("config.zig");
const log = @import("log.zig");
const sys = @import("sys.zig");

pub const format_version = 1;
const block = 512;
const manifest_max = 1 << 20;
const chunk_len = 1 << 20;
const decode_slack = 8 << 20;

pub const Raw = struct {
    offset: u64,
    device: ?[]const u8 = null,
};

pub const Target = struct {
    partition: ?[]const u8 = null,
    file: ?[]const u8 = null,
    raw: ?Raw = null,
};

pub const Image = struct {
    file: []const u8,
    target: Target,
    compression: ?[]const u8 = null,
    size: u64,
    install_size: ?u64 = null,
    sha256: []const u8,

    pub fn installSize(i: Image) u64 {
        return i.install_size orelse i.size;
    }
};

pub const Manifest = struct {
    format: u32,
    machine: []const u8,
    version: []const u8,
    layout: []const u8,
    allow_downgrade: bool = false,
    images: []const Image,
};

pub const Entry = struct {
    name: []const u8,
    offset: u64,
    size: u64,
};

pub const Error = error{
    NotABundle,
    ManifestMissing,
    ManifestInvalid,
    FormatUnsupported,
    WrongMachine,
    WrongLayout,
    ImageMissing,
    ImageSizeMismatch,
    HashMismatch,
    TargetInvalid,
    TargetUnknown,
    TargetTooSmall,
    CompressionUnsupported,
    DecompressFailed,
    SignatureRequired,
    OutOfMemory,
} || sys.Error;

pub fn reason(err: anyerror) []const u8 {
    return switch (err) {
        error.NotABundle => "not a bundle archive",
        error.ManifestMissing => "manifest.json is not the first entry",
        error.ManifestInvalid => "manifest.json is not valid",
        error.FormatUnsupported => "bundle format is not supported",
        error.WrongMachine => "bundle is for another machine",
        error.WrongLayout => "bundle is for another partition layout",
        error.ImageMissing => "an image named in the manifest is missing",
        error.ImageSizeMismatch => "an image has the wrong size",
        error.HashMismatch => "an image does not match its SHA-256",
        error.TargetInvalid => "an image has an invalid target",
        error.TargetUnknown => "an image targets an unknown partition",
        error.TargetTooSmall => "an image does not fit its partition",
        error.CompressionUnsupported => "an image uses unsupported compression",
        error.DecompressFailed => "an image failed to decompress",
        error.SignatureRequired => "signature verification is not available yet",
        else => @errorName(err),
    };
}

/// Reports progress on the console in ten-percent steps.
pub const Progress = struct {
    total: u64,
    done: u64 = 0,
    last_step: u64 = 0,
    label: []const u8,

    pub fn add(p: *Progress, n: u64) void {
        p.done += n;
        if (p.total == 0) return;
        const step = (p.done * 10) / p.total;
        if (step > p.last_step) {
            p.last_step = step;
            log.print("{s}: {d}%", .{ p.label, @min(step * 10, 100) });
        }
    }
};

pub const Bundle = struct {
    fd: sys.fd_t,
    manifest: Manifest,
    manifest_hash: [Sha256.digest_length]u8,
    entries: []const Entry,
    signed: bool,

    /// Opens a bundle and reads its manifest and entry table. Nothing is
    /// verified beyond the archive structure.
    pub fn open(arena: std.mem.Allocator, p: [:0]const u8) Error!Bundle {
        const fd = try sys.openRead(p);
        errdefer sys.close(fd);
        const file_size = try sys.fileSize(fd);

        var entries: std.ArrayList(Entry) = .empty;
        var pos: u64 = 0;
        var header: [block]u8 = undefined;
        while (pos + block <= file_size) {
            if (try sys.preadAll(fd, &header, pos) != block) return error.NotABundle;
            if (std.mem.allEqual(u8, &header, 0)) break;
            if (!std.mem.eql(u8, header[257..262], "ustar")) return error.NotABundle;
            const size = parseOctal(header[124..136]) orelse return error.NotABundle;
            const data = pos + block;
            if (data + size > file_size) return error.NotABundle;
            const kind = header[156];
            if (kind == '0' or kind == 0) {
                const name = std.mem.sliceTo(header[0..100], 0);
                const prefix = std.mem.sliceTo(header[345..500], 0);
                const full = if (prefix.len == 0)
                    try arena.dupe(u8, name)
                else
                    try std.fmt.allocPrint(arena, "{s}/{s}", .{ prefix, name });
                try entries.append(arena, .{ .name = full, .offset = data, .size = size });
            }
            pos = data + std.mem.alignForward(u64, size, block);
        }

        if (entries.items.len == 0) return error.NotABundle;
        const first = entries.items[0];
        if (!std.mem.eql(u8, first.name, "manifest.json")) return error.ManifestMissing;
        if (first.size == 0 or first.size > manifest_max) return error.ManifestInvalid;

        const text = try arena.alloc(u8, @intCast(first.size));
        if (try sys.preadAll(fd, text, first.offset) != text.len) return error.NotABundle;
        var hash: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(text, &hash, .{});

        const manifest = std.json.parseFromSliceLeaky(Manifest, arena, text, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch return error.ManifestInvalid;

        var b: Bundle = .{
            .fd = fd,
            .manifest = manifest,
            .manifest_hash = hash,
            .entries = entries.items,
            .signed = false,
        };
        b.signed = b.find("manifest.sig") != null;
        return b;
    }

    pub fn close(b: *Bundle) void {
        sys.close(b.fd);
    }

    pub fn find(b: *const Bundle, name: []const u8) ?Entry {
        for (b.entries) |e| {
            if (std.mem.eql(u8, e.name, name)) return e;
        }
        return null;
    }

    pub fn hashHex(b: *const Bundle) [Sha256.digest_length * 2]u8 {
        return std.fmt.bytesToHex(b.manifest_hash, .lower);
    }

    /// Checks the manifest against this unit: format, machine, layout, and
    /// that every image is present with the declared size and a usable
    /// target. `trusted_keys` is the number of public keys the unit carries.
    pub fn checkFor(b: *const Bundle, cfg: ?config.Config, trusted_keys: usize) Error!void {
        const m = b.manifest;
        if (m.format != format_version) return error.FormatUnsupported;
        // Signature verification lands with the signing phase. Until then a
        // unit that carries keys accepts nothing, so it never installs a
        // bundle it could not check.
        if (trusted_keys > 0) return error.SignatureRequired;
        if (cfg) |c| {
            if (!std.mem.eql(u8, m.machine, c.machine)) return error.WrongMachine;
            if (!std.mem.eql(u8, m.layout, c.disk.layout)) return error.WrongLayout;
        }
        for (m.images) |img| {
            const entry = b.find(img.file) orelse return error.ImageMissing;
            if (entry.size != img.size) return error.ImageSizeMismatch;
            if (img.sha256.len != Sha256.digest_length * 2) return error.ManifestInvalid;

            var kinds: usize = 0;
            if (img.target.partition) |label| {
                kinds += 1;
                if (cfg) |c| {
                    if (c.labelIndex(label) == null) return error.TargetUnknown;
                }
            }
            if (img.target.file) |f| {
                kinds += 1;
                if (!validRelPath(f)) return error.TargetInvalid;
            }
            if (img.target.raw != null) kinds += 1;
            if (kinds != 1) return error.TargetInvalid;

            if (img.compression) |c| {
                if (!std.mem.eql(u8, c, "zstd")) return error.CompressionUnsupported;
                if (img.target.partition == null) return error.TargetInvalid;
            }
        }
    }

    /// Reads the whole bundle once and checks every image's SHA-256.
    pub fn verify(b: *const Bundle, gpa: std.mem.Allocator, progress: ?*Progress) Error!void {
        const buf = try gpa.alloc(u8, chunk_len);
        defer gpa.free(buf);
        for (b.manifest.images) |img| {
            const entry = b.find(img.file) orelse return error.ImageMissing;
            var hasher: Sha256 = .init(.{});
            var done: u64 = 0;
            while (done < entry.size) {
                const want: usize = @intCast(@min(buf.len, entry.size - done));
                const n = try sys.preadAll(b.fd, buf[0..want], entry.offset + done);
                if (n != want) return error.NotABundle;
                hasher.update(buf[0..n]);
                done += n;
                if (progress) |p| p.add(n);
            }
            try expectHash(&hasher, img.sha256);
        }
    }

    pub fn totalSize(b: *const Bundle) u64 {
        var total: u64 = 0;
        for (b.manifest.images) |img| total += img.size;
        return total;
    }

    /// Reads a whole stored image into memory, checking its hash. For boot
    /// files and bootloader regions, which are small and never compressed.
    pub fn readImage(b: *const Bundle, gpa: std.mem.Allocator, img: Image) Error![]u8 {
        const entry = b.find(img.file) orelse return error.ImageMissing;
        const data = try gpa.alloc(u8, @intCast(entry.size));
        errdefer gpa.free(data);
        if (try sys.preadAll(b.fd, data, entry.offset) != data.len) return error.NotABundle;
        var hasher: Sha256 = .init(.{});
        hasher.update(data);
        try expectHash(&hasher, img.sha256);
        return data;
    }

    /// Streams a partition image to `out`, decompressing when the manifest
    /// says so, and checks the hash of the stored bytes. The hash result is
    /// known only at the end, after the data has been written.
    pub fn writeImage(
        b: *const Bundle,
        gpa: std.mem.Allocator,
        img: Image,
        out: sys.fd_t,
        progress: ?*Progress,
    ) Error!void {
        const entry = b.find(img.file) orelse return error.ImageMissing;
        const buf = try gpa.alloc(u8, chunk_len);
        defer gpa.free(buf);

        if (img.compression == null) {
            var hasher: Sha256 = .init(.{});
            var done: u64 = 0;
            while (done < entry.size) {
                const want: usize = @intCast(@min(buf.len, entry.size - done));
                const n = try sys.preadAll(b.fd, buf[0..want], entry.offset + done);
                if (n != want) return error.NotABundle;
                hasher.update(buf[0..n]);
                try sys.writeAll(out, buf[0..n]);
                done += n;
                if (progress) |p| p.add(n);
            }
            return expectHash(&hasher, img.sha256);
        }

        const in_buf = try gpa.alloc(u8, zstd.block_size_max * 2);
        defer gpa.free(in_buf);
        // The decoder moves its whole window to the front of this buffer each
        // time the space after it fills, so the slack sets how often that
        // copy happens: one window copied per `decode_slack` bytes of output.
        const window = try gpa.alloc(u8, zstd.default_window_len + decode_slack);
        defer gpa.free(window);

        var source: EntryReader = .init(b.fd, entry, in_buf, progress);
        var decompress: zstd.Decompress = .init(&source.interface, window, .{});
        var written: u64 = 0;
        while (true) {
            const n = decompress.reader.readSliceShort(buf) catch {
                if (source.err) |e| return e;
                return error.DecompressFailed;
            };
            if (n == 0) break;
            written += n;
            if (written > img.installSize()) return error.TargetTooSmall;
            try sys.writeAll(out, buf[0..n]);
            if (n < buf.len) break;
        }
        if (source.remaining != 0) return error.DecompressFailed;
        if (img.install_size) |want| {
            if (written != want) return error.ImageSizeMismatch;
        }
        try expectHash(&source.hasher, img.sha256);
    }
};

/// A `std.Io.Reader` over one archive entry that hashes what it delivers.
const EntryReader = struct {
    fd: sys.fd_t,
    pos: u64,
    remaining: u64,
    hasher: Sha256,
    progress: ?*Progress,
    err: ?sys.Error = null,
    interface: std.Io.Reader,

    fn init(fd: sys.fd_t, entry: Entry, buffer: []u8, progress: ?*Progress) EntryReader {
        return .{
            .fd = fd,
            .pos = entry.offset,
            .remaining = entry.size,
            .hasher = .init(.{}),
            .progress = progress,
            .interface = .{
                .vtable = &.{ .stream = stream },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *EntryReader = @alignCast(@fieldParentPtr("interface", r));
        if (self.remaining == 0) return error.EndOfStream;
        const dest = limit.slice(try w.writableSliceGreedy(1));
        const want: usize = @intCast(@min(dest.len, self.remaining));
        const n = sys.preadAll(self.fd, dest[0..want], self.pos) catch |e| {
            self.err = e;
            return error.ReadFailed;
        };
        if (n == 0) return error.EndOfStream;
        self.hasher.update(dest[0..n]);
        self.pos += n;
        self.remaining -= n;
        if (self.progress) |p| p.add(n);
        w.advance(n);
        return n;
    }
};

fn expectHash(hasher: *Sha256, want_hex: []const u8) Error!void {
    const got = std.fmt.bytesToHex(hasher.finalResult(), .lower);
    if (!std.ascii.eqlIgnoreCase(&got, want_hex)) return error.HashMismatch;
}

fn parseOctal(field: []const u8) ?u64 {
    const text = std.mem.trim(u8, field, " \x00");
    if (text.len == 0) return 0;
    return std.fmt.parseInt(u64, text, 8) catch null;
}

/// A boot-partition path must be relative and stay inside the partition.
pub fn validRelPath(p: []const u8) bool {
    if (p.len == 0 or p[0] == '/') return false;
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

test "validRelPath" {
    try std.testing.expect(validRelPath("vmlinuz"));
    try std.testing.expect(validRelPath("extlinux/extlinux.conf"));
    try std.testing.expect(!validRelPath("/vmlinuz"));
    try std.testing.expect(!validRelPath("../vmlinuz"));
    try std.testing.expect(!validRelPath("a//b"));
}

test "parseOctal" {
    try std.testing.expectEqual(@as(?u64, 0o1234), parseOctal("00000001234\x00"));
    try std.testing.expectEqual(@as(?u64, null), parseOctal("9"));
}
