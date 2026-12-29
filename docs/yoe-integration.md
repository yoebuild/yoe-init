# Yoe changes

Part of the [yoe-init specification](spec.md).

## New units

| Unit         | Module                        | Purpose                                                                                                                                                                                                                                                                                                                        |
| ------------ | ----------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `zig`        | `module-core` (toolchain)     | The Zig compiler, run on the host architecture. Alpine packages zig for aarch64 and x86_64, which covers every build host; target architectures (armv7, riscv64, and others) are reached by cross-compiling, so no compiler is needed for them                                                                                 |
| `yoe-init`   | `module-core`                 | The yoe-init source tree ([yoebuild/yoe-init](https://github.com/yoebuild/yoe-init)); builds with `zig build -Dtarget=…` in the host-architecture container (`container_arch = "host"`, as `go_binary` does). Produces a single static binary, installed as `/init` in the initramfs and as `/usr/sbin/yoe-init` in the rootfs |
| `busybox`    | `module-alpine` (passthrough) | Already in Alpine                                                                                                                                                                                                                                                                                                              |
| `e2fsprogs`  | `module-alpine` (passthrough) | e2fsck for the boot path's rootfs check (busybox's fsck applet only dispatches to an external checker); mke2fs for formatting data and rootfs                                                                                                                                                                                  |
| `dosfstools` | `module-alpine` (passthrough) | mkfs.vfat for formatting the boot partition after a repartition                                                                                                                                                                                                                                                                |

`yoe-init` is the first non-trivial Zig unit; v1 inlines the build steps in the
unit.

## New image type: `initramfs`

A new image kind that assembles a cpio archive instead of a partitioned disk.
Inputs:

- A list of packages (`yoe-init`, `busybox`, `e2fsprogs`, `dosfstools`) to
  install into a staging root.
- A list of files/dirs to inject (configuration, public keys, hooks, the splash
  logo, mount points).

Output: a single uncompressed, reproducible `<name>.cpio` file in the image's
output directory. The artifact is content-addressed, and the kernel build
compresses it.

This is a strict subset of what the existing `image` class does (no partition
table, no bootloader, no filesystem) — it can either be a new `initramfs(...)`
builtin or a mode of the existing image builder. Lean toward a separate builder:
the cpio path is simple enough that sharing code with the disk-image path costs
more in conditionals than it saves.

## Machine configuration and splash assets

yoe generates `/etc/yoe-init.json` (see [Configuration](configuration.md)) from
the machine's `partition()` definitions and new machine fields for the target
disk match, data policy, watchdog, console, and splash settings, and injects it
into the initramfs. When the project configures a signing key, its public key
goes to `/etc/yoe-init/keys/` in the initramfs and the rootfs; otherwise that
directory is empty. The project supplies the splash logo as a PNG; yoe converts
it to raw BGRA at build time. Machines add platform hooks as files injected
under `/etc/yoe-init/hooks/<stage>/`.

## Kernel-unit extension

Add a kernel-unit field (or `kernel_config(...)` extension) for:

```python
kernel(
    name = "linux-aarch64",
    ...
    initramfs = ":boot-initramfs",   # name of an initramfs image unit
    initramfs_compression = "zstd",  # or "xz"
)
```

When set:

- The kernel unit gains the initramfs cpio as a dependency in the resolve graph.
- The kernel `.config` is post-processed before build: `CONFIG_INITRAMFS_SOURCE`
  is set to the resolved cpio path, `CONFIG_BLK_DEV_INITRD=y` is forced, and
  `CONFIG_INITRAMFS_COMPRESSION_*` and the matching `CONFIG_RD_*` are set from
  `initramfs_compression`.
- The kernel unit's content hash incorporates the cpio's content hash (see the
  "gate `fmt.Fprintf` on a non-empty value" rule in yoe's CLAUDE.md —
  unconditional hash inclusion would re-hash every kernel today and force a full
  rebuild; gate on `initramfs != ""`).

## Bundle packaging

A new Starlark builtin, `package_update()`, registered in yoe's
`internal/starlark/builtins.go` alongside the existing machine-level builtins
(`kernel()`, `uboot()`, `partition()`) and invoked from a machine or project
task. It takes:

- A rootfs image artifact.
- Boot files (kernel, dtb, and the like) and their paths on the boot partition.
- Optional bootloader images and their disk offsets.
- A version.

…and emits `<name>-<version>.yupd`: it compresses the rootfs with zstd, writes
the manifest with the layout hash and each image's size and SHA-256, and, when
the project configures a signing key, signs it with that Ed25519 key using Go's
`crypto/ed25519`. This is a new package type alongside `.apk` and disk images.

## Documentation

yoe-init documentation lives in this repo; yoe's docs link here.

- `docs/updater.md` — replaces and supersedes any prior updater doc; describes
  the boot and update flow, the bundle format, how to bring up a new machine,
  and the signed and unsigned modes.
- `docs/initramfs.md` — how the initramfs image type works, what goes in it, how
  to extend it (e.g., for board-specific firmware blobs).
- In yoe: the `kernel` unit reference doc gains the `initramfs = …` field; the
  flag is marked `(planned)` until the kernel-unit extension lands.
