# yoe-init

yoe-init is the init, updater, and provisioning tool for
[yoe](https://github.com/yoebuild/yoe) images: a single static Zig binary that
runs as PID 1 in an initramfs built into the kernel image.

**Status:** early. Updates (unsigned or signed), blank-disk provisioning, MBR
and GPT disks, hooks, the watchdog, and the splash screen work under QEMU x86_64
with Alpine images built by yoe. No real board has booted through yoe-init yet.
The [specification](docs/spec.md) describes the full design.

## Building

```sh
zig build test
zig build -Dtarget=x86_64-linux-musl --release=small
```

yoe-init builds with Zig 0.17. yoe builds and packages it through the `yoe-init`
unit; see
[Image Updates with yoe-init](https://github.com/yoebuild/yoe/blob/main/docs/updates.md).

## Features

- Single-image updates (no A/B) from USB, SD, or a bundle downloaded to the data
  partition.
- Update bundles (`.yupd`) checked with SHA-256, using Zig's standard library.
- Optional Ed25519 signing: unsigned for a simple developer flow or products
  with low security needs, signed for products that need it.
- Self-provisioning: a blank unit partitions its disk and installs from
  removable media.
- An interrupted update is completed or recovered on the next boot; a partly
  written system never boots.
- Boot files are written only when they changed.
- A splash screen with progress on units that have a display, and status on the
  console everywhere.
- Per-machine hooks at defined boot stages.
- A rescue shell when the unit can neither boot nor update.
- Carries forward most of the
  [yoe-distro updater](https://github.com/YoeDistro/yoe-distro/blob/master/docs/updater.md)
  design.

## Documentation

- [Specification](docs/spec.md)
