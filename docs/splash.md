# Splash screen

Part of the [yoe-init specification](spec.md).

The splash runs on units with a display and never affects the boot path: if any
part of it fails, yoe-init logs the error to the console, turns the splash off,
and continues.

**Display access.** The Linux fbdev subsystem accepts no new drivers, and its
`/dev/fb0` interface is now usually DRM's fbdev emulation, which distributions
are starting to disable. yoe-init therefore draws through DRM/KMS directly:

1. Wait up to `splash.display_wait_s` for `/dev/dri/card*`, since display
   drivers may probe after `/init` starts. yoe-init does not hold up boot for
   this wait: it looks for the display again each time it waits on a disk,
   media, or a child process, and the splash appears as soon as a display does.
2. Find a connected connector and its preferred mode, allocate an XRGB8888 dumb
   buffer (`DRM_IOCTL_MODE_CREATE_DUMB`), `mmap` it, add a framebuffer, and set
   the CRTC. These are plain ioctls; libdrm is not needed.
3. If there is no DRM device, fall back to `/dev/fb0` (older vendor kernels). If
   neither exists, use the console only.

This covers SoC display drivers, `virtio-gpu` under QEMU, and `simpledrm` (the
firmware framebuffer from EFI or U-Boot).

**Content.** A logo centered on `splash.background`, with a progress bar and a
one-line status message below it. yoe converts the project's logo to
`/etc/yoe-init/logo` at build time: the magic `YLG1`, the width and height as
little-endian 16-bit values, then the pixels as BGRA with straight alpha. The
initramfs compression keeps it small. Text uses a built-in 8×16 bitmap font
(ASCII) scaled by an integer factor for the display height. `splash.rotation`
(0, 90, 180, 270) rotates in software for portrait panels.

**Screens.**

| Screen   | Shown when                           | Content                     |
| -------- | ------------------------------------ | --------------------------- |
| Boot     | Normal boot                          | Logo                        |
| Progress | Disk initialization, update          | Logo, progress bar, status  |
| Prompt   | Update from removable media finished | Logo, "Remove update media" |
| Error    | Rescue                               | Logo, the reason for rescue |

**Kernel console.** yoe-init puts the active VT into graphics mode (`KDSETMODE`
`KD_GRAPHICS`) while the splash is up, so fbcon does not draw over it. Machines
with a display should also boot with `quiet`.

**Minimum time.** A normal boot can hand over before a monitor has finished
changing modes, so the logo is never seen. With `splash.min_s` set, yoe-init
waits before `switch_root` until the splash has been up that long, and keeps
servicing the watchdog. Units without a display do not wait.

**Handoff.** Before `switch_root`, yoe-init restores `KD_TEXT` and closes the
DRM file descriptor, which releases DRM master so the application or compositor
in the rootfs can take the display. The kernel removes the splash framebuffer at
that point; see [Open Questions](roadmap.md#open-questions).
