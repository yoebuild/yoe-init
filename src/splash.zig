//! Splash screen: a logo, a progress bar, and one status message, drawn
//! through DRM/KMS with `/dev/fb0` as the fallback.
//!
//! The splash never affects the boot path. Every failure turns it off and
//! boot continues on the console alone. It does not wait for a display
//! either: `poll` runs from yoe-init's wait loops and picks the display up
//! when its driver appears, until `display_wait_s` has passed.

const std = @import("std");
const linux = std.os.linux;
const config = @import("config.zig");
const log = @import("log.zig");
const sys = @import("sys.zig");

/// ASCII 0x20 to 0x7E, 8x16, one byte per row. From unscii-16 by Viznut,
/// which is in the public domain.
const font = @embedFile("font8x16.bin");
const glyph_w = 8;
const glyph_h = 16;

pub const logo_path = "/etc/yoe-init/logo";
/// Logo file: this magic, width and height as little-endian u16, then BGRA
/// pixels.
pub const logo_magic = "YLG1";

const text_color = 0xFFFFFF;
const error_color = 0xFF8080;
const bar_color = 0xFFFFFF;
const bar_track = 0x404040;

// --- kernel interfaces ----------------------------------------------------

fn drmIowr(nr: u32, comptime T: type) u32 {
    return (3 << 30) | (@as(u32, @sizeOf(T)) << 16) | ('d' << 8) | nr;
}

const DrmCardRes = extern struct {
    fb_id_ptr: u64 = 0,
    crtc_id_ptr: u64 = 0,
    connector_id_ptr: u64 = 0,
    encoder_id_ptr: u64 = 0,
    count_fbs: u32 = 0,
    count_crtcs: u32 = 0,
    count_connectors: u32 = 0,
    count_encoders: u32 = 0,
    min_width: u32 = 0,
    max_width: u32 = 0,
    min_height: u32 = 0,
    max_height: u32 = 0,
};

const DrmModeInfo = extern struct {
    clock: u32 = 0,
    hdisplay: u16 = 0,
    hsync_start: u16 = 0,
    hsync_end: u16 = 0,
    htotal: u16 = 0,
    hskew: u16 = 0,
    vdisplay: u16 = 0,
    vsync_start: u16 = 0,
    vsync_end: u16 = 0,
    vtotal: u16 = 0,
    vscan: u16 = 0,
    vrefresh: u32 = 0,
    flags: u32 = 0,
    type: u32 = 0,
    name: [32]u8 = @splat(0),
};

const DrmCrtc = extern struct {
    set_connectors_ptr: u64 = 0,
    count_connectors: u32 = 0,
    crtc_id: u32 = 0,
    fb_id: u32 = 0,
    x: u32 = 0,
    y: u32 = 0,
    gamma_size: u32 = 0,
    mode_valid: u32 = 0,
    mode: DrmModeInfo = .{},
};

const DrmEncoder = extern struct {
    encoder_id: u32 = 0,
    encoder_type: u32 = 0,
    crtc_id: u32 = 0,
    possible_crtcs: u32 = 0,
    possible_clones: u32 = 0,
};

const DrmConnector = extern struct {
    encoders_ptr: u64 = 0,
    modes_ptr: u64 = 0,
    props_ptr: u64 = 0,
    prop_values_ptr: u64 = 0,
    count_modes: u32 = 0,
    count_props: u32 = 0,
    count_encoders: u32 = 0,
    encoder_id: u32 = 0,
    connector_id: u32 = 0,
    connector_type: u32 = 0,
    connector_type_id: u32 = 0,
    connection: u32 = 0,
    mm_width: u32 = 0,
    mm_height: u32 = 0,
    subpixel: u32 = 0,
    pad: u32 = 0,
};

const DrmFbCmd = extern struct {
    fb_id: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    pitch: u32 = 0,
    bpp: u32 = 0,
    depth: u32 = 0,
    handle: u32 = 0,
};

const DrmFbDirty = extern struct {
    fb_id: u32 = 0,
    flags: u32 = 0,
    color: u32 = 0,
    num_clips: u32 = 0,
    clips_ptr: u64 = 0,
};

const DrmCreateDumb = extern struct {
    height: u32 = 0,
    width: u32 = 0,
    bpp: u32 = 0,
    flags: u32 = 0,
    handle: u32 = 0,
    pitch: u32 = 0,
    size: u64 = 0,
};

const DrmMapDumb = extern struct {
    handle: u32 = 0,
    pad: u32 = 0,
    offset: u64 = 0,
};

const drm_mode_type_preferred = 1 << 3;
const drm_connected = 1;

const FbBitfield = extern struct {
    offset: u32 = 0,
    length: u32 = 0,
    msb_right: u32 = 0,
};

const FbVarScreeninfo = extern struct {
    xres: u32 = 0,
    yres: u32 = 0,
    xres_virtual: u32 = 0,
    yres_virtual: u32 = 0,
    xoffset: u32 = 0,
    yoffset: u32 = 0,
    bits_per_pixel: u32 = 0,
    grayscale: u32 = 0,
    red: FbBitfield = .{},
    green: FbBitfield = .{},
    blue: FbBitfield = .{},
    transp: FbBitfield = .{},
    rest: [20]u32 = @splat(0),
};

const FbFixScreeninfo = extern struct {
    id: [16]u8 = @splat(0),
    smem_start: c_ulong = 0,
    smem_len: u32 = 0,
    type: u32 = 0,
    type_aux: u32 = 0,
    visual: u32 = 0,
    xpanstep: u16 = 0,
    ypanstep: u16 = 0,
    ywrapstep: u16 = 0,
    line_length: u32 = 0,
    mmio_start: c_ulong = 0,
    mmio_len: u32 = 0,
    accel: u32 = 0,
    capabilities: u16 = 0,
    reserved: [2]u16 = @splat(0),
};

const FBIOGET_VSCREENINFO = 0x4600;
const FBIOGET_FSCREENINFO = 0x4602;
const KDSETMODE = 0x4B3A;
const KD_TEXT = 0;
const KD_GRAPHICS = 1;

fn ioctl(fd: sys.fd_t, request: u32, arg: anytype) bool {
    return linux.errno(linux.ioctl(fd, request, @intFromPtr(arg))) == .SUCCESS;
}

// --- display ----------------------------------------------------------------

const Display = struct {
    fd: sys.fd_t,
    drm: bool,
    width: u32,
    height: u32,
    pitch: u32,
    bpp: u32,
    map: []align(std.heap.page_size_min) u8,
    fb_id: u32 = 0,
    /// Channel positions, for fbdev formats other than XRGB8888.
    red: FbBitfield = .{ .offset = 16, .length = 8 },
    green: FbBitfield = .{ .offset = 8, .length = 8 },
    blue: FbBitfield = .{ .offset = 0, .length = 8 },

    fn close(d: *Display) void {
        _ = linux.munmap(d.map.ptr, d.map.len);
        sys.close(d.fd);
    }
};

fn mapBuffer(fd: sys.fd_t, len: usize, offset: u64) ?[]align(std.heap.page_size_min) u8 {
    const rc = linux.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, @intCast(offset));
    if (linux.errno(rc) != .SUCCESS) return null;
    const ptr: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(rc);
    return ptr[0..len];
}

fn openDrm() ?Display {
    for (0..4) |n| {
        var pbuf: sys.PathBuf = undefined;
        const fd = sys.open(sys.path(&pbuf, "/dev/dri/card{d}", .{n}), .{ .ACCMODE = .RDWR }, 0) catch continue;
        if (setupDrm(fd)) |d| return d;
        sys.close(fd);
    }
    return null;
}

fn setupDrm(fd: sys.fd_t) ?Display {
    var crtcs: [16]u32 = undefined;
    var connectors: [16]u32 = undefined;
    var res: DrmCardRes = .{};
    if (!ioctl(fd, drmIowr(0xA0, DrmCardRes), &res)) return null;
    if (res.count_crtcs == 0 or res.count_connectors == 0) return null;
    res = .{
        .crtc_id_ptr = @intFromPtr(&crtcs),
        .count_crtcs = @min(res.count_crtcs, crtcs.len),
        .connector_id_ptr = @intFromPtr(&connectors),
        .count_connectors = @min(res.count_connectors, connectors.len),
    };
    const want_crtcs = res.count_crtcs;
    const want_connectors = res.count_connectors;
    if (!ioctl(fd, drmIowr(0xA0, DrmCardRes), &res)) return null;
    if (res.count_crtcs > want_crtcs or res.count_connectors > want_connectors) return null;

    for (connectors[0..res.count_connectors]) |connector_id| {
        var modes: [128]DrmModeInfo = undefined;
        var encoders: [8]u32 = undefined;
        // The first call makes the kernel probe the connector.
        var conn: DrmConnector = .{ .connector_id = connector_id };
        if (!ioctl(fd, drmIowr(0xA7, DrmConnector), &conn)) continue;
        if (conn.connection != drm_connected or conn.count_modes == 0) continue;
        if (conn.count_modes > modes.len or conn.count_encoders > encoders.len) continue;
        conn = .{
            .connector_id = connector_id,
            .modes_ptr = @intFromPtr(&modes),
            .count_modes = conn.count_modes,
            .encoders_ptr = @intFromPtr(&encoders),
            .count_encoders = conn.count_encoders,
        };
        const have_modes = conn.count_modes;
        const have_encoders = conn.count_encoders;
        if (!ioctl(fd, drmIowr(0xA7, DrmConnector), &conn)) continue;
        if (conn.count_modes == 0 or conn.count_modes > have_modes or conn.count_encoders > have_encoders) continue;

        var mode = modes[0];
        for (modes[0..conn.count_modes]) |m| {
            if (m.type & drm_mode_type_preferred != 0) {
                mode = m;
                break;
            }
        }

        var crtc_id: u32 = 0;
        if (conn.encoder_id != 0) {
            var enc: DrmEncoder = .{ .encoder_id = conn.encoder_id };
            if (ioctl(fd, drmIowr(0xA6, DrmEncoder), &enc)) crtc_id = enc.crtc_id;
        }
        if (crtc_id == 0) {
            for (encoders[0..conn.count_encoders]) |encoder_id| {
                var enc: DrmEncoder = .{ .encoder_id = encoder_id };
                if (!ioctl(fd, drmIowr(0xA6, DrmEncoder), &enc)) continue;
                for (crtcs[0..res.count_crtcs], 0..) |id, i| {
                    if (enc.possible_crtcs & (@as(u32, 1) << @intCast(i)) != 0) {
                        crtc_id = id;
                        break;
                    }
                }
                if (crtc_id != 0) break;
            }
        }
        if (crtc_id == 0) continue;

        var dumb: DrmCreateDumb = .{ .width = mode.hdisplay, .height = mode.vdisplay, .bpp = 32 };
        if (!ioctl(fd, drmIowr(0xB2, DrmCreateDumb), &dumb)) continue;
        var fb: DrmFbCmd = .{
            .width = dumb.width,
            .height = dumb.height,
            .pitch = dumb.pitch,
            .bpp = 32,
            .depth = 24,
            .handle = dumb.handle,
        };
        if (!ioctl(fd, drmIowr(0xAE, DrmFbCmd), &fb)) continue;
        var map_req: DrmMapDumb = .{ .handle = dumb.handle };
        if (!ioctl(fd, drmIowr(0xB3, DrmMapDumb), &map_req)) continue;
        const map = mapBuffer(fd, @intCast(dumb.size), map_req.offset) orelse continue;
        @memset(map, 0);

        var id = connector_id;
        var crtc: DrmCrtc = .{
            .set_connectors_ptr = @intFromPtr(&id),
            .count_connectors = 1,
            .crtc_id = crtc_id,
            .fb_id = fb.fb_id,
            .mode_valid = 1,
            .mode = mode,
        };
        if (!ioctl(fd, drmIowr(0xA2, DrmCrtc), &crtc)) {
            _ = linux.munmap(map.ptr, map.len);
            continue;
        }
        return .{
            .fd = fd,
            .drm = true,
            .width = dumb.width,
            .height = dumb.height,
            .pitch = dumb.pitch,
            .bpp = 32,
            .map = map,
            .fb_id = fb.fb_id,
        };
    }
    return null;
}

fn openFbdev() ?Display {
    const fd = sys.open("/dev/fb0", .{ .ACCMODE = .RDWR }, 0) catch return null;
    var v: FbVarScreeninfo = .{};
    var f: FbFixScreeninfo = .{};
    if (ioctl(fd, FBIOGET_VSCREENINFO, &v) and ioctl(fd, FBIOGET_FSCREENINFO, &f) and
        (v.bits_per_pixel == 32 or v.bits_per_pixel == 16) and f.line_length != 0)
    {
        if (mapBuffer(fd, @as(usize, f.line_length) * v.yres, 0)) |map| {
            return .{
                .fd = fd,
                .drm = false,
                .width = v.xres,
                .height = v.yres,
                .pitch = f.line_length,
                .bpp = v.bits_per_pixel,
                .map = map,
                .red = v.red,
                .green = v.green,
                .blue = v.blue,
            };
        }
    }
    sys.close(fd);
    return null;
}

// --- state --------------------------------------------------------------------

const Logo = struct {
    width: u32,
    height: u32,
    /// BGRA.
    pixels: []const u8,
};

var enabled = false;
var display: ?Display = null;
var deadline_ms: u64 = 0;
var last_try_ms: u64 = 0;
var min_ms: u64 = 0;
var shown_ms: u64 = 0;
var tty_fd: ?sys.fd_t = null;

var rotation: u32 = 0;
var background: u32 = 0;
var logo: ?Logo = null;

/// The picture in display orientation after rotation, XRGB8888.
var canvas: []u32 = &.{};
var canvas_w: u32 = 0;
var canvas_h: u32 = 0;

var message_buf: [160]u8 = undefined;
var message: []const u8 = "";
var message_is_error = false;
var percent: ?u8 = null;

/// Starts the splash when the machine enables it. Returns at once; the
/// display is picked up by `poll` if it is not there yet.
pub fn start(arena: std.mem.Allocator, cfg: config.Splash) void {
    if (!cfg.enabled) return;
    enabled = true;
    rotation = if (cfg.rotation == 90 or cfg.rotation == 180 or cfg.rotation == 270) cfg.rotation else 0;
    background = parseColor(cfg.background) orelse 0;
    logo = loadLogo(arena);
    min_ms = @as(u64, cfg.min_s) * 1000;
    deadline_ms = sys.nowMs() + @as(u64, cfg.display_wait_s) * 1000;
    tryOpen();
}

/// Called from yoe-init's wait loops.
pub fn poll() void {
    if (!enabled or display != null) return;
    const now = sys.nowMs();
    if (now >= deadline_ms) {
        enabled = false;
        return;
    }
    if (now - last_try_ms < 100) return;
    tryOpen();
}

fn tryOpen() void {
    last_try_ms = sys.nowMs();
    var d = openDrm() orelse openFbdev() orelse return;
    const swap = rotation == 90 or rotation == 270;
    canvas_w = if (swap) d.height else d.width;
    canvas_h = if (swap) d.width else d.height;
    canvas = std.heap.page_allocator.alloc(u32, @as(usize, canvas_w) * canvas_h) catch {
        d.close();
        enabled = false;
        return;
    };
    display = d;

    // Keep the kernel's text console from drawing over the splash.
    if (sys.open("/dev/tty0", .{ .ACCMODE = .RDWR }, 0)) |fd| {
        _ = linux.ioctl(fd, KDSETMODE, KD_GRAPHICS);
        tty_fd = fd;
    } else |_| {}

    log.print("splash on {s}, {d}x{d}", .{ if (d.drm) "DRM" else "/dev/fb0", d.width, d.height });
    draw();
    shown_ms = sys.nowMs();
}

/// Waits until the splash has been up for its minimum time. A monitor can
/// take a second or more to show a picture after a mode change, longer than
/// a normal boot needs. Returns at once on a unit without a display.
pub fn hold() void {
    if (display == null) return;
    sys.waitMs(remainingMs(shown_ms, min_ms, sys.nowMs()));
}

fn remainingMs(shown: u64, min: u64, now: u64) u64 {
    return (shown + min) -| now;
}

/// Shows a one-line status message below the logo.
pub fn status(text: []const u8) void {
    setMessage(text, false);
    draw();
}

/// Shows the reason the unit stopped. Stays up while the rescue shell runs.
pub fn showError(text: []const u8) void {
    percent = null;
    setMessage(text, true);
    draw();
}

/// Shows the progress bar at `done` of `total`.
pub fn progress(done: u64, total: u64) void {
    if (total == 0) return;
    const p: u8 = @intCast(@min(done * 100 / total, 100));
    if (percent != null and percent.? == p) return;
    percent = p;
    draw();
}

/// Removes the progress bar.
pub fn progressDone() void {
    if (percent == null) return;
    percent = null;
    draw();
}

/// Keeps the picture on the display after yoe-init is replaced by another
/// program (the rescue shell): the display stays open in that program.
pub fn keep() void {
    if (display) |d| _ = linux.fcntl(d.fd, linux.F.SETFD, 0);
}

/// Releases the display so the root filesystem can take it.
pub fn stop() void {
    enabled = false;
    if (tty_fd) |fd| {
        _ = linux.ioctl(fd, KDSETMODE, KD_TEXT);
        sys.close(fd);
        tty_fd = null;
    }
    if (display) |*d| {
        // Closing the device drops DRM master and the splash framebuffer.
        d.close();
        display = null;
    }
}

fn setMessage(text: []const u8, is_error: bool) void {
    const n = @min(text.len, message_buf.len);
    for (text[0..n], 0..) |c, i| message_buf[i] = if (c >= 0x20 and c < 0x7F) c else ' ';
    message = message_buf[0..n];
    message_is_error = is_error;
}

fn parseColor(s: []const u8) ?u32 {
    if (s.len != 7 or s[0] != '#') return null;
    return std.fmt.parseInt(u32, s[1..], 16) catch null;
}

fn loadLogo(arena: std.mem.Allocator) ?Logo {
    const data = sys.readFile(arena, logo_path, 64 << 20) catch return null;
    if (data.len < 8 or !std.mem.eql(u8, data[0..4], logo_magic)) return null;
    const w = std.mem.readInt(u16, data[4..6], .little);
    const h = std.mem.readInt(u16, data[6..8], .little);
    if (w == 0 or h == 0 or data.len != 8 + @as(usize, w) * h * 4) return null;
    return .{ .width = w, .height = h, .pixels = data[8..] };
}

// --- drawing ----------------------------------------------------------------

fn fillRect(x: u32, y: u32, w: u32, h: u32, color: u32) void {
    if (x >= canvas_w or y >= canvas_h) return;
    const x1 = @min(x + w, canvas_w);
    const y1 = @min(y + h, canvas_h);
    var row = y;
    while (row < y1) : (row += 1) {
        @memset(canvas[@as(usize, row) * canvas_w + x ..][0 .. x1 - x], color);
    }
}

fn drawText(text: []const u8, x: u32, y: u32, scale: u32, color: u32) void {
    for (text, 0..) |c, i| {
        if (c < 0x20 or c > 0x7E) continue;
        const glyph = font[(@as(usize, c) - 0x20) * glyph_h ..][0..glyph_h];
        const gx = x + @as(u32, @intCast(i)) * glyph_w * scale;
        for (glyph, 0..) |bits, row| {
            for (0..glyph_w) |col| {
                if (bits & (@as(u8, 0x80) >> @intCast(col)) == 0) continue;
                fillRect(gx + @as(u32, @intCast(col)) * scale, y + @as(u32, @intCast(row)) * scale, scale, scale, color);
            }
        }
    }
}

/// Draws `text` centered, on as many lines as it needs, up to `max_lines`.
fn drawCentered(text: []const u8, top: u32, scale: u32, color: u32, max_lines: u32) void {
    const per_line = @max(canvas_w / (glyph_w * scale), 1);
    var rest = text;
    var line: u32 = 0;
    while (rest.len > 0 and line < max_lines) : (line += 1) {
        var take: usize = @min(rest.len, per_line);
        // Break at a space when the text continues.
        if (take < rest.len) {
            if (std.mem.lastIndexOfScalar(u8, rest[0..take], ' ')) |sp| {
                if (sp > 0) take = sp;
            }
        }
        const part = rest[0..take];
        const width: u32 = @intCast(part.len * glyph_w * scale);
        drawText(part, (canvas_w - @min(width, canvas_w)) / 2, top + line * (glyph_h + 4) * scale, scale, color);
        rest = std.mem.trimStart(u8, rest[take..], " ");
    }
}

fn drawLogo(l: Logo) void {
    if (l.width > canvas_w or l.height > canvas_h) return;
    const x0 = (canvas_w - l.width) / 2;
    // A little above the middle, which leaves room for the bar and message.
    const y0 = (canvas_h - l.height) * 2 / 5;
    var y: u32 = 0;
    while (y < l.height) : (y += 1) {
        const src = l.pixels[@as(usize, y) * l.width * 4 ..][0 .. l.width * 4];
        const dst = canvas[@as(usize, y0 + y) * canvas_w + x0 ..][0..l.width];
        for (dst, 0..) |*px, x| {
            const a: u32 = src[x * 4 + 3];
            if (a == 0) continue;
            const b: u32 = src[x * 4];
            const g: u32 = src[x * 4 + 1];
            const r: u32 = src[x * 4 + 2];
            if (a == 255) {
                px.* = (r << 16) | (g << 8) | b;
                continue;
            }
            const bg = px.*;
            const br = (bg >> 16) & 0xFF;
            const bgc = (bg >> 8) & 0xFF;
            const bb = bg & 0xFF;
            px.* = (((r * a + br * (255 - a)) / 255) << 16) |
                (((g * a + bgc * (255 - a)) / 255) << 8) |
                ((b * a + bb * (255 - a)) / 255);
        }
    }
}

fn draw() void {
    if (display == null) return;
    @memset(canvas, background);
    if (logo) |l| drawLogo(l);

    const scale = std.math.clamp(@min(canvas_w, canvas_h) / 240, 1, 8);
    const bar_w = canvas_w / 2;
    const bar_h = 6 * scale;
    const bar_y = canvas_h * 3 / 4;
    if (percent) |p| {
        fillRect((canvas_w - bar_w) / 2, bar_y, bar_w, bar_h, bar_track);
        fillRect((canvas_w - bar_w) / 2, bar_y, bar_w * p / 100, bar_h, bar_color);
    }
    if (message.len > 0) {
        const color: u32 = if (message_is_error) error_color else text_color;
        drawCentered(message, bar_y + bar_h + 8 * scale, scale, color, if (message_is_error) 4 else 2);
    }
    present();
}

fn pack(d: *const Display, px: u32) u32 {
    const r = (px >> 16) & 0xFF;
    const g = (px >> 8) & 0xFF;
    const b = px & 0xFF;
    return ((r >> @intCast(8 - @min(d.red.length, 8))) << @intCast(d.red.offset)) |
        ((g >> @intCast(8 - @min(d.green.length, 8))) << @intCast(d.green.offset)) |
        ((b >> @intCast(8 - @min(d.blue.length, 8))) << @intCast(d.blue.offset));
}

/// Copies the canvas to the display, rotating as configured.
fn present() void {
    const d = &(display orelse return);
    const xrgb = d.bpp == 32 and d.red.offset == 16 and d.green.offset == 8 and d.blue.offset == 0;
    var py: u32 = 0;
    while (py < d.height) : (py += 1) {
        const row = d.map[@as(usize, py) * d.pitch ..];
        if (rotation == 0 and xrgb) {
            const src = std.mem.sliceAsBytes(canvas[@as(usize, py) * canvas_w ..][0..canvas_w]);
            @memcpy(row[0..src.len], src);
            continue;
        }
        var px: u32 = 0;
        while (px < d.width) : (px += 1) {
            // Canvas position that lands on display pixel (px, py).
            const cx = switch (rotation) {
                90 => py,
                180 => d.width - 1 - px,
                270 => d.height - 1 - py,
                else => px,
            };
            const cy = switch (rotation) {
                90 => d.width - 1 - px,
                180 => d.height - 1 - py,
                270 => px,
                else => py,
            };
            const value = pack(d, canvas[@as(usize, cy) * canvas_w + cx]);
            if (d.bpp == 32) {
                std.mem.writeInt(u32, row[px * 4 ..][0..4], value, .little);
            } else {
                std.mem.writeInt(u16, row[px * 2 ..][0..2], @truncate(value), .little);
            }
        }
    }
    if (d.drm) {
        // Drivers that copy the buffer to the screen (virtio-gpu, USB
        // displays) need to be told it changed. Others ignore this.
        var dirty: DrmFbDirty = .{ .fb_id = d.fb_id };
        _ = ioctl(d.fd, drmIowr(0xB1, DrmFbDirty), &dirty);
    }
}

test "parseColor" {
    try std.testing.expectEqual(@as(?u32, 0x102030), parseColor("#102030"));
    try std.testing.expectEqual(@as(?u32, null), parseColor("black"));
}

test "remainingMs" {
    try std.testing.expectEqual(3000, remainingMs(500, 3000, 500));
    try std.testing.expectEqual(2200, remainingMs(500, 3000, 1300));
    try std.testing.expectEqual(0, remainingMs(500, 3000, 3500));
    try std.testing.expectEqual(0, remainingMs(500, 3000, 9000));
    try std.testing.expectEqual(0, remainingMs(500, 0, 500));
}

test "kernel structure sizes" {
    try std.testing.expectEqual(64, @sizeOf(DrmCardRes));
    try std.testing.expectEqual(68, @sizeOf(DrmModeInfo));
    try std.testing.expectEqual(104, @sizeOf(DrmCrtc));
    try std.testing.expectEqual(20, @sizeOf(DrmEncoder));
    try std.testing.expectEqual(80, @sizeOf(DrmConnector));
    try std.testing.expectEqual(28, @sizeOf(DrmFbCmd));
    try std.testing.expectEqual(24, @sizeOf(DrmFbDirty));
    try std.testing.expectEqual(32, @sizeOf(DrmCreateDumb));
    try std.testing.expectEqual(16, @sizeOf(DrmMapDumb));
    try std.testing.expectEqual(160, @sizeOf(FbVarScreeninfo));
}

test "text is drawn into the canvas" {
    var pixels: [64 * 32]u32 = @splat(0);
    canvas = &pixels;
    canvas_w = 64;
    canvas_h = 32;
    defer canvas = &.{};
    drawText("A", 0, 0, 1, 0xFFFFFF);
    // Row 2 of 'A' in the font is 0x18: two pixels in the middle.
    try std.testing.expectEqual(@as(u32, 0), pixels[2 * 64 + 2]);
    try std.testing.expectEqual(@as(u32, 0xFFFFFF), pixels[2 * 64 + 3]);
    try std.testing.expectEqual(@as(u32, 0xFFFFFF), pixels[2 * 64 + 4]);
    try std.testing.expectEqual(@as(u32, 0), pixels[2 * 64 + 5]);
}
