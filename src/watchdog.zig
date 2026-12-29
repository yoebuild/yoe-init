//! Hardware watchdog. When the machine configures one, yoe-init arms it at
//! start and services it from every wait loop, so a long update is not reset
//! and a stalled yoe-init is. It stays armed across the switch to the root
//! filesystem, which takes over within the timeout.

const std = @import("std");
const linux = std.os.linux;
const log = @import("log.zig");
const sys = @import("sys.zig");

// <linux/watchdog.h>
const WDIOC_SETOPTIONS = 0x80045704;
const WDIOC_KEEPALIVE = 0x80045705;
const WDIOC_SETTIMEOUT = 0xC0045706;
const WDIOS_DISABLECARD = 0x0001;

var fd: ?sys.fd_t = null;
var last_ms: u64 = 0;

/// Opens the device, which arms it, and sets the timeout.
pub fn start(device: [:0]const u8, timeout_s: u32) void {
    // Display drivers and watchdog drivers may still be probing.
    const deadline = sys.nowMs() + 2000;
    const opened = while (true) {
        if (sys.open(device, .{ .ACCMODE = .WRONLY }, 0)) |f| break f else |_| {}
        if (sys.nowMs() >= deadline) {
            log.print("warning: cannot open the watchdog {s}: {s}", .{ device, sys.errnoName() });
            return;
        }
        sys.sleepMs(50);
    };
    var t: c_int = @intCast(timeout_s);
    if (linux.errno(linux.ioctl(opened, WDIOC_SETTIMEOUT, @intFromPtr(&t))) != .SUCCESS) {
        log.print("warning: the watchdog did not accept a {d} s timeout", .{timeout_s});
    }
    fd = opened;
    last_ms = sys.nowMs();
    log.print("watchdog {s} armed, {d} s", .{ device, t });
}

/// Services the watchdog, at most once a second.
pub fn service() void {
    const f = fd orelse return;
    const now = sys.nowMs();
    if (now - last_ms < 1000) return;
    last_ms = now;
    var dummy: c_int = 0;
    _ = linux.ioctl(f, WDIOC_KEEPALIVE, @intFromPtr(&dummy));
}

/// Services the watchdog now. Used just before the root filesystem takes
/// over, so it has the whole timeout to start its own servicing.
pub fn serviceNow() void {
    last_ms = 0;
    service();
}

/// Stops the watchdog where the driver allows it, before the rescue shell.
/// A driver built with `nowayout` keeps running and resets the unit.
pub fn stop() void {
    const f = fd orelse return;
    fd = null;
    var opt: c_int = WDIOS_DISABLECARD;
    _ = linux.ioctl(f, WDIOC_SETOPTIONS, @intFromPtr(&opt));
    // The "magic close" character tells the driver the close is intended.
    sys.writeAll(f, "V") catch {};
    sys.close(f);
}
