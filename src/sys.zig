//! Thin wrappers over Linux syscalls. yoe-init depends only on the kernel ABI,
//! so everything here goes through `std.os.linux` directly.

const std = @import("std");
const linux = std.os.linux;

pub const fd_t = linux.fd_t;

pub const Error = error{ NotFound, Exists, Busy, NoSpace, Sys };

/// errno of the most recent failed call, kept for error messages.
pub var last_errno: linux.E = .SUCCESS;

pub fn check(rc: usize) Error!usize {
    const e = linux.errno(rc);
    if (e == .SUCCESS) return rc;
    last_errno = e;
    return switch (e) {
        .NOENT, .NXIO, .NODEV => error.NotFound,
        .EXIST => error.Exists,
        .BUSY => error.Busy,
        .NOSPC => error.NoSpace,
        else => error.Sys,
    };
}

pub fn errnoName() []const u8 {
    return @tagName(last_errno);
}

pub const max_path = 512;
pub const PathBuf = [max_path]u8;

/// Formats a NUL-terminated path into `buf`.
pub fn path(buf: *PathBuf, comptime fmt: []const u8, args: anytype) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, fmt, args, 0) catch @panic("path too long");
}

pub fn open(p: [:0]const u8, flags: linux.O, mode: linux.mode_t) Error!fd_t {
    var f = flags;
    f.CLOEXEC = true;
    return @intCast(try check(linux.open(p.ptr, f, mode)));
}

pub fn openRead(p: [:0]const u8) Error!fd_t {
    return open(p, .{ .ACCMODE = .RDONLY }, 0);
}

pub fn close(fd: fd_t) void {
    _ = linux.close(fd);
}

/// Reads until `buf` is full or end of file. Returns the number of bytes read.
pub fn readAll(fd: fd_t, buf: []u8) Error!usize {
    var n: usize = 0;
    while (n < buf.len) {
        const rc = linux.read(fd, buf.ptr + n, buf.len - n);
        if (linux.errno(rc) == .INTR) continue;
        const got = try check(rc);
        if (got == 0) break;
        n += got;
    }
    return n;
}

pub fn preadAll(fd: fd_t, buf: []u8, offset: u64) Error!usize {
    var n: usize = 0;
    while (n < buf.len) {
        const rc = linux.pread(fd, buf.ptr + n, buf.len - n, @intCast(offset + n));
        if (linux.errno(rc) == .INTR) continue;
        const got = try check(rc);
        if (got == 0) break;
        n += got;
    }
    return n;
}

pub fn writeAll(fd: fd_t, data: []const u8) Error!void {
    var n: usize = 0;
    while (n < data.len) {
        const rc = linux.write(fd, data.ptr + n, data.len - n);
        if (linux.errno(rc) == .INTR) continue;
        n += try check(rc);
    }
}

pub fn pwriteAll(fd: fd_t, data: []const u8, offset: u64) Error!void {
    var n: usize = 0;
    while (n < data.len) {
        const rc = linux.pwrite(fd, data.ptr + n, data.len - n, @intCast(offset + n));
        if (linux.errno(rc) == .INTR) continue;
        n += try check(rc);
    }
}

pub fn fsync(fd: fd_t) Error!void {
    _ = try check(linux.fsync(fd));
}

pub fn seekTo(fd: fd_t, offset: u64) Error!void {
    _ = try check(linux.lseek(fd, @intCast(offset), linux.SEEK.SET));
}

pub fn fileSize(fd: fd_t) Error!u64 {
    const end = try check(linux.lseek(fd, 0, linux.SEEK.END));
    return end;
}

pub fn exists(p: [:0]const u8) bool {
    return linux.errno(linux.access(p.ptr, 0)) == .SUCCESS;
}

/// Reads a whole file, up to `max` bytes. Caller owns the result.
pub fn readFile(gpa: std.mem.Allocator, p: [:0]const u8, max: usize) ![]u8 {
    const fd = try openRead(p);
    defer close(fd);
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = try readAll(fd, &chunk);
        if (n == 0) break;
        if (list.items.len + n > max) return error.TooBig;
        try list.appendSlice(gpa, chunk[0..n]);
        if (n < chunk.len) break;
    }
    return list.toOwnedSlice(gpa);
}

/// Reads a small text file (sysfs attribute) into `buf`, trimmed.
pub fn readSmall(p: [:0]const u8, buf: []u8) Error![]const u8 {
    const fd = try openRead(p);
    defer close(fd);
    const n = try readAll(fd, buf);
    return std.mem.trim(u8, buf[0..n], " \t\r\n");
}

fn dirName(p: []const u8) []const u8 {
    const i = std.mem.lastIndexOfScalar(u8, p, '/') orelse return ".";
    return if (i == 0) "/" else p[0..i];
}

pub fn fsyncDirOf(p: []const u8) Error!void {
    var buf: PathBuf = undefined;
    const fd = try open(path(&buf, "{s}", .{dirName(p)}), .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
    defer close(fd);
    try fsync(fd);
}

/// Writes `data` to `p` through a temporary file and a rename, syncing the
/// file and its directory, so a power loss leaves the old or the new content.
pub fn writeFileAtomic(p: [:0]const u8, data: []const u8) Error!void {
    var buf: PathBuf = undefined;
    const tmp = path(&buf, "{s}.new", .{p});
    const fd = try open(tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    {
        errdefer close(fd);
        try writeAll(fd, data);
        try fsync(fd);
    }
    close(fd);
    _ = try check(linux.rename(tmp.ptr, p.ptr));
    try fsyncDirOf(p);
}

pub fn unlink(p: [:0]const u8) Error!void {
    _ = try check(linux.unlink(p.ptr));
}

pub fn mkdir(p: [:0]const u8) Error!void {
    _ = check(linux.mkdir(p.ptr, 0o755)) catch |err| switch (err) {
        error.Exists => return,
        else => return err,
    };
}

/// Creates `p` and any missing parents.
pub fn mkdirP(p: []const u8) Error!void {
    var buf: PathBuf = undefined;
    var i: usize = 1;
    while (i <= p.len) : (i += 1) {
        if (i == p.len or p[i] == '/') {
            try mkdir(path(&buf, "{s}", .{p[0..i]}));
        }
    }
}

pub fn mount(
    source: ?[:0]const u8,
    target: [:0]const u8,
    fstype: ?[:0]const u8,
    flags: u32,
    data: ?[:0]const u8,
) Error!void {
    _ = try check(linux.mount(
        if (source) |s| s.ptr else null,
        target.ptr,
        if (fstype) |t| t.ptr else null,
        flags,
        if (data) |d| @intFromPtr(d.ptr) else 0,
    ));
}

pub fn umount(target: [:0]const u8) Error!void {
    _ = try check(linux.umount(target.ptr));
}

pub fn nowMs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

pub fn sleepMs(ms: u64) void {
    var req: linux.timespec = .{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast((ms % 1000) * 1_000_000),
    };
    var rem: linux.timespec = undefined;
    while (linux.errno(linux.nanosleep(&req, &rem)) == .INTR) req = rem;
}

pub const child_env = [_:null]?[*:0]const u8{
    "HOME=/",
    "TERM=linux",
    "PATH=/usr/sbin:/usr/bin:/sbin:/bin",
};

/// Called from every wait loop in yoe-init, so a long operation keeps the
/// watchdog serviced and the splash moving.
pub var tick: ?*const fn () void = null;

pub fn poll() void {
    if (tick) |f| f();
}

/// Sleeps in short steps, calling `tick` between them.
pub fn waitMs(ms: u64) void {
    const deadline = nowMs() + ms;
    while (true) {
        poll();
        const now = nowMs();
        if (now >= deadline) return;
        sleepMs(@min(deadline - now, 100));
    }
}

/// Fills `buf` with random bytes. Early in boot the kernel's pool may not be
/// seeded yet; partition GUIDs do not need more than this provides.
pub fn random(buf: []u8) void {
    const GRND_INSECURE = 0x4;
    var n: usize = 0;
    while (n < buf.len) {
        const rc = linux.getrandom(buf.ptr + n, buf.len - n, GRND_INSECURE);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS) break;
        n += rc;
    }
    if (n < buf.len) {
        // No getrandom: fall back to the clock.
        var seed = nowMs() *% 0x9E3779B97F4A7C15;
        for (buf[n..]) |*b| {
            seed = seed *% 6364136223846793005 +% 1442695040888963407;
            b.* = @truncate(seed >> 56);
        }
    }
}

/// Status reported for a program stopped at its time limit.
pub const timed_out = 124;

/// Runs a program and waits for it. Returns its exit status; a child killed
/// by a signal reports 128 plus the signal number.
pub fn run(argv: []const [:0]const u8) Error!u8 {
    return runEnv(argv, &child_env, null);
}

/// Like `run`, with an environment and an optional time limit. A program
/// still running at the limit is killed and reports `timed_out`.
pub fn runEnv(argv: []const [:0]const u8, env: [*:null]const ?[*:0]const u8, limit_ms: ?u64) Error!u8 {
    var args: [32:null]?[*:0]const u8 = @splat(null);
    if (argv.len >= args.len) @panic("too many arguments");
    for (argv, 0..) |a, i| args[i] = a.ptr;

    const pid = try check(linux.fork());
    if (pid == 0) {
        _ = linux.execve(args[0].?, &args, env);
        linux.exit(127);
    }
    const deadline: ?u64 = if (limit_ms) |ms| nowMs() + ms else null;
    var killed = false;
    var status: i32 = 0;
    var step: u64 = 2;
    while (true) {
        const rc = linux.wait4(@intCast(pid), &status, linux.W.NOHANG, null);
        if (linux.errno(rc) == .INTR) continue;
        if (try check(rc) != 0) break;
        poll();
        if (deadline) |d| {
            if (!killed and nowMs() >= d) {
                _ = linux.kill(@intCast(pid), linux.SIG.KILL);
                killed = true;
            }
        }
        // Short programs finish within a few milliseconds; back off after.
        sleepMs(step);
        step = @min(step * 2, 50);
    }
    // Collect anything the program left behind; PID 1 inherits orphans.
    reap();
    if (killed) return timed_out;
    const s: u32 = @bitCast(status);
    if (s & 0x7f == 0) return @intCast((s >> 8) & 0xff);
    return @intCast(128 + (s & 0x7f));
}

/// Collects children that exited without being waited for.
pub fn reap() void {
    var status: i32 = 0;
    while (true) {
        const rc = linux.wait4(-1, &status, linux.W.NOHANG, null);
        if (linux.errno(rc) != .SUCCESS or rc == 0) break;
    }
}

pub const DirEntry = struct {
    name: []const u8,
    kind: u8,
};

/// Iterates a directory with `getdents64`. Skips `.` and `..`.
pub const Dir = struct {
    fd: fd_t,
    buf: [4096]u8 align(8) = undefined,
    pos: usize = 0,
    end: usize = 0,

    pub fn open(p: [:0]const u8) Error!Dir {
        return .{ .fd = try sys_open_dir(p) };
    }

    pub fn deinit(d: *Dir) void {
        close(d.fd);
    }

    pub fn next(d: *Dir) Error!?DirEntry {
        while (true) {
            if (d.pos >= d.end) {
                const n = try check(linux.getdents64(d.fd, &d.buf, d.buf.len));
                if (n == 0) return null;
                d.pos = 0;
                d.end = n;
            }
            const base = d.buf[d.pos..];
            const reclen = std.mem.readInt(u16, base[16..18], .little);
            const kind = base[18];
            const name = std.mem.sliceTo(base[19..reclen], 0);
            d.pos += reclen;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            return .{ .name = name, .kind = kind };
        }
    }
};

fn sys_open_dir(p: [:0]const u8) Error!fd_t {
    return open(p, .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
}

fn devOf(dirfd: fd_t, name: [*:0]const u8) Error!struct { major: u32, minor: u32, is_dir: bool } {
    var st: linux.Statx = undefined;
    _ = try check(linux.statx(dirfd, name, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st));
    return .{
        .major = st.dev_major,
        .minor = st.dev_minor,
        .is_dir = (st.mode & linux.S.IFMT) == linux.S.IFDIR,
    };
}

/// Removes everything inside `p` that lives on the same filesystem as `p`
/// itself; mount points below it are left alone. `p` is kept.
pub fn removeContents(p: [:0]const u8) Error!void {
    const fd = try sys_open_dir(p);
    defer close(fd);
    const root = try devOf(fd, ".");
    try removeContentsFd(fd, root.major, root.minor);
}

fn removeContentsFd(dirfd: fd_t, major: u32, minor: u32) Error!void {
    var d: Dir = .{ .fd = dirfd };
    var name_buf: [256]u8 = undefined;
    while (try d.next()) |entry| {
        const name = std.fmt.bufPrintSentinel(&name_buf, "{s}", .{entry.name}, 0) catch continue;
        const st = devOf(dirfd, name.ptr) catch continue;
        if (st.major != major or st.minor != minor) continue;
        if (st.is_dir) {
            const rc = linux.openat(dirfd, name.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
            if (linux.errno(rc) == .SUCCESS) {
                const sub: fd_t = @intCast(rc);
                removeContentsFd(sub, major, minor) catch {};
                close(sub);
            }
            if (linux.errno(linux.unlinkat(dirfd, name.ptr, linux.AT.REMOVEDIR)) != .SUCCESS) continue;
        } else {
            if (linux.errno(linux.unlinkat(dirfd, name.ptr, 0)) != .SUCCESS) continue;
        }
        // The directory changed under the iterator; start over so no entry
        // is skipped. An entry that could not be removed (a directory that
        // holds a mount point, for example) is passed over instead, so the
        // walk always ends.
        _ = linux.lseek(dirfd, 0, linux.SEEK.SET);
        d.pos = 0;
        d.end = 0;
    }
}

/// Removes a directory tree, including `p`. A missing path is not an error.
pub fn removeTree(p: [:0]const u8) Error!void {
    removeContents(p) catch |err| switch (err) {
        error.NotFound => return,
        else => return err,
    };
    _ = try check(linux.rmdir(p.ptr));
}
