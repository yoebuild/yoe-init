//! yoe-init: init, updater, and provisioning tool for yoe images.
//!
//! As PID 1 in the initramfs it runs the boot flow. Started any other way it
//! is a command-line tool for the root filesystem.

const std = @import("std");
const linux = std.os.linux;
const build_options = @import("build_options");
const bundle = @import("bundle.zig");
const config = @import("config.zig");
const init = @import("init.zig");
const log = @import("log.zig");
const sys = @import("sys.zig");

pub const panic = std.debug.FullPanic(panicHandler);

fn panicHandler(msg: []const u8, first_trace_addr: ?usize) noreturn {
    _ = first_trace_addr;
    if (linux.getpid() == 1) {
        // The kernel panics when PID 1 exits, so end in the rescue shell.
        init.rescue("internal error: {s}", .{msg});
    }
    log.print("internal error: {s}", .{msg});
    linux.exit_group(2);
}

pub fn main(process: std.process.Init.Minimal) u8 {
    if (linux.getpid() == 1) init.run();

    log.prefix = "";
    const args = process.args.vector;
    if (args.len >= 2) {
        const cmd = std.mem.span(args[1]);
        if (std.mem.eql(u8, cmd, "verify") and args.len == 3) return verify(std.mem.span(args[2]));
        if (std.mem.eql(u8, cmd, "version")) {
            log.print("yoe-init {s}", .{build_options.version});
            return 0;
        }
    }
    log.print(
        \\usage: yoe-init verify <bundle.yupd>   check a bundle for this unit
        \\       yoe-init version                show the version
    , .{});
    return 2;
}

/// Checks a bundle the same way the boot flow does: against this unit's
/// machine and layout when a configuration is present, and every image hash.
fn verify(path: [:0]const u8) u8 {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var cfg: ?config.Config = null;
    if (sys.readFile(arena, config.path, 1 << 20)) |text| {
        cfg = config.parse(arena, text) catch {
            log.print("{s} is not valid", .{config.path});
            return 1;
        };
    } else |_| {
        log.print("no {s}: machine and layout are not checked", .{config.path});
    }

    var keys: usize = 0;
    if (sys.Dir.open(init.keys_dir)) |d| {
        var dir = d;
        defer dir.deinit();
        while (dir.next() catch null) |e| {
            if (std.mem.endsWith(u8, e.name, ".pub")) keys += 1;
        }
    } else |_| {}

    var b = bundle.Bundle.open(arena, path) catch |err| return rejected(path, err);
    defer b.close();
    b.checkFor(cfg, keys) catch |err| return rejected(path, err);
    b.verify(std.heap.page_allocator, null) catch |err| return rejected(path, err);

    log.print("{s}: ok, version {s} for {s}", .{ path, b.manifest.version, b.manifest.machine });
    return 0;
}

fn rejected(path: []const u8, err: anyerror) u8 {
    if (err == error.Sys or err == error.NotFound) {
        log.print("{s}: {s}", .{ path, sys.errnoName() });
    } else {
        log.print("{s}: rejected: {s}", .{ path, bundle.reason(err) });
    }
    return 1;
}

test {
    _ = @import("blk.zig");
    _ = @import("bundle.zig");
    _ = @import("config.zig");
    _ = @import("ptable.zig");
    _ = @import("version.zig");
}
