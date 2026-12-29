//! The PID 1 flow: prepare the disk, decide between update, boot, and rescue,
//! and hand off to the root filesystem.

const std = @import("std");
const linux = std.os.linux;
const blk = @import("blk.zig");
const bundle = @import("bundle.zig");
const config = @import("config.zig");
const log = @import("log.zig");
const ptable = @import("ptable.zig");
const sys = @import("sys.zig");
const version = @import("version.zig");

const state_dir = "/data/yoe-init";
const installing_path = state_dir ++ "/installing.json";
const installed_path = state_dir ++ "/installed.json";
const status_path = state_dir ++ "/status.json";
const update_dir = "/data/update";
const recovery_dir = "/data/recovery";
pub const keys_dir = "/etc/yoe-init/keys";

const overlay_options = "index=off,metacopy=off,redirect_dir=off,xino=off";

const gpa = std.heap.page_allocator;

const Source = enum { removable, staged, recovery };

const Candidate = struct {
    path: [:0]const u8,
    file_version: []const u8,
    source: Source,
    /// Disk that holds a removable candidate.
    media: blk.Name = .{},
};

const Unit = struct {
    arena: std.mem.Allocator,
    cfg: config.Config,
    disk: blk.Name,
    keys: usize,
    started_ms: u64,
    /// Mount points of removable media that are currently mounted.
    mounted: std.ArrayList([:0]const u8) = .empty,

    fn partDev(u: *const Unit, buf: *sys.PathBuf, index: usize) [:0]const u8 {
        return sys.path(buf, "/dev/{s}", .{blk.partName(u.disk.str(), index + 1).str()});
    }

    fn roleDev(u: *const Unit, buf: *sys.PathBuf, role: []const u8) [:0]const u8 {
        return u.partDev(buf, u.cfg.roleIndex(role).?);
    }
};

/// Entry point when running as PID 1. Never returns.
pub fn run() noreturn {
    const started_ms = sys.nowMs();
    earlyMounts();
    openConsole("/dev/console");
    log.print("starting", .{});

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    const arena = arena_state.allocator();

    const text = sys.readFile(arena, config.path, 1 << 20) catch
        rescue("cannot read " ++ config.path, .{});
    const cfg = config.parse(arena, text) catch
        rescue(config.path ++ " is not valid", .{});
    if (cfg.console) |c| {
        var buf: sys.PathBuf = undefined;
        openConsole(sys.path(&buf, "/dev/{s}", .{c}));
    }

    var unit: Unit = .{
        .arena = arena,
        .cfg = cfg,
        .disk = findDisk(arena, cfg),
        .keys = countKeys(),
        .started_ms = started_ms,
    };
    log.print("machine {s}, target disk {s}", .{ cfg.machine, unit.disk.str() });
    if (unit.keys == 0) log.print("no trusted keys: unsigned updates are accepted", .{});

    checkDisk(&unit);
    mountData(&unit);

    const reboot_needed = decide(&unit);
    unmountMedia(&unit);
    if (reboot_needed) reboot();
    boot(&unit);
}

fn earlyMounts() void {
    const flags = linux.MS.NOSUID;
    for ([_][]const u8{ "/dev", "/proc", "/sys", "/run", "/data", "/boot", "/rootfs", "/newroot", "/media" }) |d| {
        sys.mkdirP(d) catch {};
    }
    sys.mount("devtmpfs", "/dev", "devtmpfs", flags, "mode=0755") catch {};
    sys.mount("proc", "/proc", "proc", flags | linux.MS.NODEV | linux.MS.NOEXEC, null) catch {};
    sys.mount("sysfs", "/sys", "sysfs", flags | linux.MS.NODEV | linux.MS.NOEXEC, null) catch {};
    sys.mount("tmpfs", "/run", "tmpfs", flags | linux.MS.NODEV, "mode=0755") catch {};
}

/// Points stdin, stdout, and stderr at the console. The kernel cannot open
/// `/dev/console` for an initramfs without device nodes, so this runs after
/// devtmpfs is mounted.
fn openConsole(p: [:0]const u8) void {
    const rc = linux.open(p.ptr, .{ .ACCMODE = .RDWR, .NOCTTY = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return;
    const fd: sys.fd_t = @intCast(rc);
    for (0..3) |i| _ = linux.dup2(fd, @intCast(i));
    if (fd > 2) sys.close(fd);
}

fn countKeys() usize {
    var dir = sys.Dir.open(keys_dir) catch return 0;
    defer dir.deinit();
    var n: usize = 0;
    while (dir.next() catch null) |e| {
        if (std.mem.endsWith(u8, e.name, ".pub")) n += 1;
    }
    return n;
}

fn findDisk(arena: std.mem.Allocator, cfg: config.Config) blk.Name {
    const deadline = sys.nowMs() + @as(u64, cfg.disk.wait_s) * 1000;
    while (true) {
        const disks = blk.listDisks(arena) catch &.{};
        var found: ?blk.Name = null;
        var count: usize = 0;
        for (disks) |d| {
            if (blk.matches(d.str(), cfg.disk.match)) {
                found = d;
                count += 1;
            }
        }
        if (count == 1) return found.?;
        if (count > 1) rescue("disk.match \"{s}\" selects {d} disks", .{ cfg.disk.match, count });
        if (sys.nowMs() >= deadline) rescue("target disk \"{s}\" did not appear", .{cfg.disk.match});
        sys.sleepMs(100);
    }
}

fn tool(comptime name: []const u8) [:0]const u8 {
    for ([_][:0]const u8{ "/usr/sbin/" ++ name, "/sbin/" ++ name, "/usr/bin/" ++ name, "/bin/" ++ name }) |p| {
        if (sys.exists(p)) return p;
    }
    return "/sbin/" ++ name;
}

fn format(dev: [:0]const u8, part: config.Partition) bool {
    var label_buf: sys.PathBuf = undefined;
    const label = sys.path(&label_buf, "{s}", .{part.label});
    log.print("formatting {s} ({s}) as {s}", .{ dev, part.label, part.fs });
    const status = if (std.mem.eql(u8, part.fs, "vfat"))
        sys.run(&.{ tool("mkfs.vfat"), "-n", label, dev })
    else
        sys.run(&.{ tool("mke2fs"), "-q", "-F", "-t", "ext4", "-L", label, dev });
    return (status catch 127) == 0;
}

/// Compares the target disk with the configured layout and creates trailing
/// partitions that are missing.
fn checkDisk(u: *Unit) void {
    const parts = u.cfg.disk.partitions;
    if (!std.mem.eql(u8, u.cfg.disk.table, "mbr")) {
        rescue("partition table type \"{s}\" is not supported yet", .{u.cfg.disk.table});
    }
    var buf: sys.PathBuf = undefined;
    const dev = sys.path(&buf, "/dev/{s}", .{u.disk.str()});
    const fd = sys.open(dev, .{ .ACCMODE = .RDWR }, 0) catch
        rescue("cannot open {s}: {s}", .{ dev, sys.errnoName() });
    defer sys.close(fd);

    var mbr = ptable.readMbr(fd) catch |err| switch (err) {
        error.NoTable => rescue("{s} has no partition table; provisioning a blank disk is not supported yet", .{dev}),
        error.GptUnsupported => rescue("{s} has a GPT, which is not supported yet", .{dev}),
        else => rescue("cannot read the partition table of {s}: {s}", .{ dev, sys.errnoName() }),
    };

    switch (ptable.check(&mbr, parts)) {
        .mismatch => rescue("the partition table of {s} does not match the configured layout", .{dev}),
        .match => {},
        .trailing_missing => |present| {
            const disk_size = blk.sizeBytes(u.disk.str()) catch 0;
            log.print("creating {d} missing partition(s) on {s}", .{ parts.len - present, dev });
            ptable.createTrailing(fd, &mbr, parts, present, disk_size) catch |err|
                rescue("cannot create partitions on {s}: {s}", .{ dev, @errorName(err) });
            ptable.reread(fd) catch
                rescue("the kernel did not accept the new partition table: {s}", .{sys.errnoName()});
            for (present..parts.len) |i| {
                var pbuf: sys.PathBuf = undefined;
                const name = blk.partName(u.disk.str(), i + 1);
                if (!blk.waitDev(name.str(), 5000)) rescue("/dev/{s} did not appear", .{name.str()});
                if (!format(u.partDev(&pbuf, i), parts[i])) rescue("cannot format /dev/{s}", .{name.str()});
            }
        },
    }

    for (parts, 0..) |p, i| {
        const want = (p.sizeBytes() catch null) orelse continue;
        const have = mbr.entries[i].?.size;
        if (have != want) {
            log.print("warning: partition {s} is {d} MiB, configured {d} MiB", .{ p.label, have >> 20, want >> 20 });
        }
    }
}

fn mountData(u: *Unit) void {
    var buf: sys.PathBuf = undefined;
    const index = u.cfg.roleIndex("data").?;
    const dev = u.partDev(&buf, index);
    if (!blk.waitDev(dev[5..], 5000)) rescue("{s} did not appear", .{dev});

    if (tryMountData(dev)) return;
    log.print("data partition did not mount; checking it", .{});
    _ = sys.run(&.{ tool("e2fsck"), "-p", dev }) catch {};
    if (tryMountData(dev)) return;

    if (!std.mem.eql(u8, u.cfg.disk.data_on_failure, "format")) {
        rescue("data partition {s} cannot be mounted", .{dev});
    }
    _ = sys.run(&.{ tool("e2fsck"), "-y", dev }) catch {};
    if (tryMountData(dev)) return;
    log.print("data partition {s} cannot be repaired; formatting it. Its contents are lost.", .{dev});
    if (!format(dev, u.cfg.disk.partitions[index]) or !tryMountData(dev)) {
        rescue("data partition {s} cannot be formatted", .{dev});
    }
}

fn tryMountData(dev: [:0]const u8) bool {
    sys.mount(dev, "/data", "ext4", linux.MS.NOSUID | linux.MS.NODEV, null) catch return false;
    sys.mkdirP(state_dir) catch {};
    return true;
}

// --- bundle discovery -------------------------------------------------------

fn scanDir(u: *Unit, list: *std.ArrayList(Candidate), dir_path: []const u8, source: Source, media: blk.Name) usize {
    var buf: sys.PathBuf = undefined;
    var dir = sys.Dir.open(sys.path(&buf, "{s}", .{dir_path})) catch return 0;
    defer dir.deinit();
    var found: usize = 0;
    while (dir.next() catch null) |e| {
        const file_version = version.fromFileName(e.name) orelse continue;
        const p = std.fmt.allocPrintSentinel(u.arena, "{s}/{s}", .{ dir_path, e.name }, 0) catch continue;
        list.append(u.arena, .{
            .path = p,
            .file_version = p[p.len - 5 - file_version.len .. p.len - 5],
            .source = source,
            .media = media,
        }) catch continue;
        found += 1;
    }
    return found;
}

/// Mounts every filesystem on disks other than the target read-only and
/// collects the bundles in their root directories.
fn scanRemovable(u: *Unit, list: *std.ArrayList(Candidate)) void {
    // A USB hub needs a moment after it registers before its ports report a
    // connected device, so give a unit with USB that long since yoe-init
    // started. After that, wait only while something is still enumerating.
    if (blk.hasUsbHost()) {
        const settle = u.started_ms + u.cfg.update.media_settle_ms;
        while (sys.nowMs() < settle) sys.sleepMs(20);
    }
    const deadline = sys.nowMs() + @as(u64, u.cfg.update.media_wait_s) * 1000;
    while (blk.mediaPending() and sys.nowMs() < deadline) sys.sleepMs(50);

    const disks = blk.listDisks(u.arena) catch return;
    for (disks) |disk| {
        if (std.mem.eql(u8, disk.str(), u.disk.str())) continue;
        const parts = blk.listParts(u.arena, disk.str()) catch continue;
        if (parts.len == 0) {
            scanDevice(u, list, disk, disk);
        } else {
            for (parts) |p| scanDevice(u, list, disk, p);
        }
    }
}

fn scanDevice(u: *Unit, list: *std.ArrayList(Candidate), disk: blk.Name, dev_name: blk.Name) void {
    var dbuf: sys.PathBuf = undefined;
    const dev = sys.path(&dbuf, "/dev/{s}", .{dev_name.str()});
    if (!blk.waitDev(dev_name.str(), 1000)) return;
    const fstype = blk.probeFs(dev).mountType() orelse return;
    const mnt = std.fmt.allocPrintSentinel(u.arena, "/media/{s}", .{dev_name.str()}, 0) catch return;
    sys.mkdirP(mnt) catch return;
    sys.mount(dev, mnt, fstype, linux.MS.RDONLY | linux.MS.NOSUID | linux.MS.NODEV, null) catch {
        log.print("cannot mount {s} ({s}): {s}", .{ dev, fstype, sys.errnoName() });
        return;
    };
    if (scanDir(u, list, mnt, .removable, disk) == 0) {
        sys.umount(mnt) catch {};
        return;
    }
    u.mounted.append(u.arena, mnt) catch {};
}

fn unmountMedia(u: *Unit) void {
    for (u.mounted.items) |mnt| sys.umount(mnt) catch {};
    u.mounted.clearRetainingCapacity();
}

fn newestFirst(_: void, a: Candidate, b: Candidate) bool {
    return version.order(a.file_version, b.file_version) == .gt;
}

// --- state on the data partition ------------------------------------------

const Record = struct {
    version: []const u8,
    manifest: []const u8 = "",
};

fn readRecord(u: *Unit, p: [:0]const u8) ?Record {
    const text = sys.readFile(u.arena, p, 4096) catch return null;
    return std.json.parseFromSliceLeaky(Record, u.arena, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch null;
}

/// Version and reason text come from bundles; keep the JSON well formed.
fn jsonSafe(buf: []u8, s: []const u8) []const u8 {
    const n = @min(buf.len, s.len);
    for (s[0..n], 0..) |c, i| {
        buf[i] = if (c == '"' or c == '\\' or c < 0x20) '_' else c;
    }
    return buf[0..n];
}

fn writeStatus(ver: []const u8, result: []const u8, why: []const u8) void {
    var vbuf: [128]u8 = undefined;
    var wbuf: [256]u8 = undefined;
    var buf: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{{\"version\":\"{s}\",\"result\":\"{s}\",\"reason\":\"{s}\"}}\n", .{
        jsonSafe(&vbuf, ver), result, jsonSafe(&wbuf, why),
    }) catch return;
    sys.writeFileAtomic(status_path, text) catch {};
}

// --- decision tree ----------------------------------------------------------

/// Runs the decision tree. Returns true when the unit must reboot before it
/// boots the root filesystem.
fn decide(u: *Unit) bool {
    var list: std.ArrayList(Candidate) = .empty;
    if (u.cfg.searches("removable")) scanRemovable(u, &list);
    if (u.cfg.searches("data")) _ = scanDir(u, &list, update_dir, .staged, .{});
    std.mem.sort(Candidate, list.items, {}, newestFirst);

    var recovery: std.ArrayList(Candidate) = .empty;
    _ = scanDir(u, &recovery, recovery_dir, .recovery, .{});
    std.mem.sort(Candidate, recovery.items, {}, newestFirst);

    // 1. An install was interrupted: finish it before anything else.
    if (readRecord(u, installing_path)) |pending| {
        log.print("an install of version {s} was interrupted", .{pending.version});
        for (list.items) |cand| {
            var b = openChecked(u, cand, true) orelse continue;
            if (!std.mem.eql(u8, &b.hashHex(), pending.manifest)) {
                b.close();
                continue;
            }
            return install(u, &b, cand);
        }
        if (installRecovery(u, recovery.items)) |r| return r;
        rescue("an install was interrupted and its bundle is no longer available", .{});
    }

    // 2. A bundle newer than the installed version.
    const installed = readRecord(u, installed_path);
    for (list.items) |cand| {
        var b = openChecked(u, cand, false) orelse continue;
        const v = b.manifest.version;
        const wanted = if (installed) |rec|
            version.newer(v, rec.version) or
                (b.manifest.allow_downgrade and version.order(v, rec.version) != .eq)
        else
            true;
        if (!wanted) {
            log.print("{s}: version {s} is not newer than installed {s}; skipped", .{ cand.path, v, installed.?.version });
            b.close();
            continue;
        }
        if (u.cfg.update.preverify and !preverify(&b, cand)) {
            b.close();
            continue;
        }
        return install(u, &b, cand);
    }

    // 3. The installed root filesystem.
    if (rootfsOk(u)) return false;

    // 4. The recovery bundle.
    log.print("the root filesystem is missing or damaged", .{});
    if (installRecovery(u, recovery.items)) |r| return r;
    rescue("no bootable root filesystem and no usable bundle", .{});
}

fn installRecovery(u: *Unit, items: []const Candidate) ?bool {
    for (items) |cand| {
        var b = openChecked(u, cand, true) orelse continue;
        log.print("installing the recovery bundle", .{});
        return install(u, &b, cand);
    }
    return null;
}

/// Opens a candidate and checks it for this unit. With `full`, also checks
/// every image hash. A staged bundle that fails is removed so it is not
/// checked again on every boot.
fn openChecked(u: *Unit, cand: Candidate, full: bool) ?bundle.Bundle {
    var b = bundle.Bundle.open(u.arena, cand.path) catch |err| {
        reject(cand, err);
        return null;
    };
    b.checkFor(u.cfg, u.keys) catch |err| {
        b.close();
        reject(cand, err);
        return null;
    };
    if (full and !preverify(&b, cand)) {
        b.close();
        return null;
    }
    return b;
}

fn preverify(b: *bundle.Bundle, cand: Candidate) bool {
    log.print("verifying {s} (version {s})", .{ cand.path, b.manifest.version });
    var progress: bundle.Progress = .{ .total = b.totalSize(), .label = "verify" };
    b.verify(gpa, &progress) catch |err| {
        reject(cand, err);
        return false;
    };
    return true;
}

fn reject(cand: Candidate, err: anyerror) void {
    log.print("{s}: rejected: {s}", .{ cand.path, bundle.reason(err) });
    if (cand.source == .staged) sys.unlink(cand.path) catch {};
}

fn rootfsOk(u: *Unit) bool {
    var buf: sys.PathBuf = undefined;
    const dev = u.roleDev(&buf, "rootfs");
    if (blk.probeFs(dev) != .ext4) return false;
    // e2fsck exit status: 0 clean, 1 errors corrected, 4 and up are failures.
    const status = sys.run(&.{ tool("e2fsck"), "-p", dev }) catch return false;
    return status < 4;
}

// --- installing -------------------------------------------------------------

/// Installs a bundle. Returns true when boot images changed and the unit
/// must reboot. Any failure after the first write ends in rescue; the
/// in-progress record makes the next boot retry.
fn install(u: *Unit, b: *bundle.Bundle, cand: Candidate) bool {
    const m = b.manifest;
    log.print("installing version {s} from {s}", .{ m.version, cand.path });

    // Check sizes before anything is written.
    for (m.images) |img| {
        const label = img.target.partition orelse continue;
        var pbuf: sys.PathBuf = undefined;
        const dev = u.partDev(&pbuf, u.cfg.labelIndex(label).?);
        const size = blk.sizeBytes(dev[5..]) catch 0;
        if (img.installSize() > size) {
            reject(cand, error.TargetTooSmall);
            fail(m.version, "an image does not fit its partition");
        }
    }

    // 1. Mark.
    var vbuf: [128]u8 = undefined;
    var buf: [512]u8 = undefined;
    const mark = std.fmt.bufPrint(&buf, "{{\"version\":\"{s}\",\"manifest\":\"{s}\"}}\n", .{
        jsonSafe(&vbuf, m.version), b.hashHex(),
    }) catch unreachable;
    sys.writeFileAtomic(installing_path, mark) catch fail(m.version, "cannot write the in-progress record");

    // 2. Partition images. The rootfs is always written.
    var total: u64 = 0;
    for (m.images) |img| {
        if (img.target.partition != null) total += img.size;
    }
    var progress: bundle.Progress = .{ .total = total, .label = "write" };
    for (m.images) |img| {
        const label = img.target.partition orelse continue;
        var pbuf: sys.PathBuf = undefined;
        const dev = u.partDev(&pbuf, u.cfg.labelIndex(label).?);
        log.print("writing {s} to {s}", .{ img.file, dev });
        const t0 = sys.nowMs();
        const fd = sys.open(dev, .{ .ACCMODE = .WRONLY }, 0) catch fail(m.version, "cannot open the target partition");
        b.writeImage(gpa, img, fd, &progress) catch |err| {
            sys.close(fd);
            fail(m.version, bundle.reason(err));
        };
        sys.fsync(fd) catch fail(m.version, "cannot sync the target partition");
        sys.close(fd);
        log.print("wrote {d} MiB in {d} ms", .{ img.installSize() >> 20, sys.nowMs() - t0 });
    }

    // 3. Overlay. Edits made on top of the old rootfs would hide files in
    //    the new one.
    if (std.mem.eql(u8, u.cfg.update.overlay, "reset")) {
        sys.removeTree("/data/overlay") catch {};
        sys.removeTree("/data/work") catch {};
    }

    // 4. Boot files, 5. bootloader regions.
    var wrote_boot = false;
    wrote_boot = installBootFiles(u, b) catch |err| fail(m.version, bundle.reason(err));
    if (installRaw(u, b) catch |err| fail(m.version, bundle.reason(err))) wrote_boot = true;

    // 6. Commit.
    const rec = std.fmt.bufPrint(&buf, "{{\"version\":\"{s}\"}}\n", .{jsonSafe(&vbuf, m.version)}) catch unreachable;
    sys.writeFileAtomic(installed_path, rec) catch fail(m.version, "cannot record the installed version");
    sys.unlink(installing_path) catch {};
    sys.fsyncDirOf(installing_path) catch {};
    if (cand.source == .staged) sys.unlink(cand.path) catch {};
    writeStatus(m.version, "installed", "");
    linux.sync();
    log.print("version {s} installed", .{m.version});

    // The bundle is closed first so its media can be unmounted.
    b.close();
    if (cand.source == .removable) {
        unmountMedia(u);
        waitForRemoval(u, cand.media);
    }
    return wrote_boot;
}

fn installBootFiles(u: *Unit, b: *bundle.Bundle) !bool {
    var any = false;
    for (b.manifest.images) |img| {
        if (img.target.file != null) any = true;
    }
    if (!any) return false;

    var dbuf: sys.PathBuf = undefined;
    const index = u.cfg.roleIndex("boot").?;
    const dev = u.partDev(&dbuf, index);
    const fstype: [:0]const u8 = if (std.mem.eql(u8, u.cfg.disk.partitions[index].fs, "vfat")) "vfat" else "ext4";
    try sys.mount(dev, "/boot", fstype, linux.MS.NOSUID | linux.MS.NODEV, null);
    defer sys.umount("/boot") catch {};

    var wrote = false;
    for (b.manifest.images) |img| {
        const rel = img.target.file orelse continue;
        const data = try b.readImage(gpa, img);
        defer gpa.free(data);
        var pbuf: sys.PathBuf = undefined;
        const dest = sys.path(&pbuf, "/boot/{s}", .{rel});

        // Skip a file whose installed content already matches.
        if (sys.readFile(gpa, dest, data.len)) |old| {
            defer gpa.free(old);
            if (std.mem.eql(u8, old, data)) {
                log.print("{s}: unchanged", .{rel});
                continue;
            }
        } else |_| {}

        log.print("writing {s}", .{rel});
        if (std.mem.lastIndexOfScalar(u8, dest, '/')) |slash| try sys.mkdirP(dest[0..slash]);
        try sys.writeFileAtomic(dest, data);
        wrote = true;
    }
    return wrote;
}

fn installRaw(u: *Unit, b: *bundle.Bundle) !bool {
    var wrote = false;
    for (b.manifest.images) |img| {
        const raw = img.target.raw orelse continue;
        if (raw.device != null) return error.TargetInvalid;

        var dbuf: sys.PathBuf = undefined;
        const dev = sys.path(&dbuf, "/dev/{s}", .{u.disk.str()});
        const fd = try sys.open(dev, .{ .ACCMODE = .RDWR }, 0);
        defer sys.close(fd);

        // A raw region may not touch the partition table or any partition.
        const start = raw.offset;
        const end = raw.offset + img.size;
        const mbr = ptable.readMbr(fd) catch return error.TargetInvalid;
        if (start < 512 and end > 446) return error.TargetInvalid;
        for (mbr.entries) |maybe| {
            const e = maybe orelse continue;
            if (start < e.end() and end > e.start) return error.TargetInvalid;
        }

        const data = try b.readImage(gpa, img);
        defer gpa.free(data);
        const old = try gpa.alloc(u8, data.len);
        defer gpa.free(old);
        if (try sys.preadAll(fd, old, start) == data.len and std.mem.eql(u8, old, data)) {
            log.print("{s}: unchanged", .{img.file});
            continue;
        }
        log.print("writing {s} at offset {d}", .{ img.file, start });
        try sys.pwriteAll(fd, data, start);
        try sys.fsync(fd);
        wrote = true;
    }
    return wrote;
}

fn waitForRemoval(u: *Unit, media: blk.Name) void {
    const limit = u.cfg.update.wait_for_removal_s;
    if (limit == 0) return;
    var buf: sys.PathBuf = undefined;
    const p = sys.path(&buf, "/sys/class/block/{s}", .{media.str()});
    if (!sys.exists(p)) return;
    log.print("update complete: remove the update media ({s})", .{media.str()});
    const deadline = sys.nowMs() + @as(u64, limit) * 1000;
    while (sys.exists(p) and sys.nowMs() < deadline) sys.sleepMs(250);
}

fn fail(ver: []const u8, why: []const u8) noreturn {
    writeStatus(ver, "failed", why);
    linux.sync();
    rescue("the update to version {s} failed: {s}", .{ ver, why });
}

// --- boot and rescue --------------------------------------------------------

fn reboot() noreturn {
    log.print("rebooting", .{});
    _ = sys.umount("/data") catch {};
    linux.sync();
    _ = linux.reboot(.MAGIC1, .MAGIC2, .RESTART, null);
    rescue("reboot failed", .{});
}

fn boot(u: *Unit) noreturn {
    var rbuf: sys.PathBuf = undefined;
    const rootfs = u.roleDev(&rbuf, "rootfs");
    sys.mount(rootfs, "/rootfs", "ext4", linux.MS.RDONLY, null) catch
        rescue("cannot mount the root filesystem {s}: {s}", .{ rootfs, sys.errnoName() });

    sys.mkdirP("/data/overlay") catch {};
    sys.mkdirP("/data/work") catch {};
    sys.mount(
        "overlay",
        "/newroot",
        "overlay",
        0,
        "lowerdir=/rootfs,upperdir=/data/overlay,workdir=/data/work," ++ overlay_options,
    ) catch rescue("cannot mount the overlay: {s}", .{sys.errnoName()});

    for ([_][:0]const u8{ "/newroot/data", "/newroot/boot", "/newroot/proc", "/newroot/sys", "/newroot/dev", "/newroot/run" }) |d| {
        sys.mkdir(d) catch {};
    }
    sys.mount("/data", "/newroot/data", null, linux.MS.MOVE, null) catch
        rescue("cannot move /data into the new root: {s}", .{sys.errnoName()});

    var bbuf: sys.PathBuf = undefined;
    const boot_index = u.cfg.roleIndex("boot").?;
    const boot_fs: [:0]const u8 = if (std.mem.eql(u8, u.cfg.disk.partitions[boot_index].fs, "vfat")) "vfat" else "ext4";
    sys.mount(u.partDev(&bbuf, boot_index), "/newroot/boot", boot_fs, linux.MS.RDONLY | linux.MS.NOSUID | linux.MS.NODEV, null) catch
        log.print("warning: cannot mount the boot partition: {s}", .{sys.errnoName()});

    if (!sys.exists("/newroot/sbin/init")) rescue("the root filesystem has no /sbin/init", .{});

    log.print("switching to the root filesystem", .{});
    for ([_][2][:0]const u8{
        .{ "/proc", "/newroot/proc" },
        .{ "/sys", "/newroot/sys" },
        .{ "/run", "/newroot/run" },
        .{ "/dev", "/newroot/dev" },
    }) |pair| {
        sys.mount(pair[0], pair[1], null, linux.MS.MOVE, null) catch
            rescue("cannot move {s} into the new root: {s}", .{ pair[0], sys.errnoName() });
    }

    // Free the memory the initramfs holds, then make /newroot the root.
    sys.removeContents("/") catch {};
    _ = linux.chdir("/newroot");
    _ = linux.mount(".", "/", null, linux.MS.MOVE, 0);
    _ = linux.chroot(".");
    _ = linux.chdir("/");

    const argv = [_:null]?[*:0]const u8{"/sbin/init"};
    _ = linux.execve("/sbin/init", &argv, &sys.child_env);
    // The initramfs is gone, so there is no shell to fall back to.
    log.print("cannot start /sbin/init", .{});
    while (true) sys.sleepMs(1000);
}

/// Shows the reason and starts a shell on the console.
pub fn rescue(comptime fmt: []const u8, args: anytype) noreturn {
    log.print("", .{});
    log.print("RESCUE: " ++ fmt, args);
    log.print("starting a shell; `reboot -f` restarts the unit", .{});
    rescueShell();
}

pub fn rescueShell() noreturn {
    _ = linux.setsid();
    _ = linux.ioctl(0, linux.T.IOCSCTTY, 1);
    const argv = [_:null]?[*:0]const u8{"/bin/sh"};
    _ = linux.execve("/bin/sh", &argv, &sys.child_env);
    log.print("cannot start /bin/sh", .{});
    while (true) sys.sleepMs(1000);
}
