---
date: 2026-05-20
updated: 2026-12-29
topic: yoe-init
---

# yoe-init: Zig init and updater in a kernel-embedded initramfs

## Summary

Replace yoe's update story — currently modelled on the
[yoe-distro `updater.installer` shell script](https://github.com/YoeDistro/yoe-distro/blob/master/sources/meta-yoe/recipes-support/updater/files/updater.installer)
([docs](https://docs.yoedistro.org/updater.html)) — with **yoe-init**: a single
static Zig binary that runs as PID 1 in the initramfs. It probes block devices,
checks and initializes the disk layout, decides between normal boot, update, and
rescue, verifies and installs update bundles, shows progress on a splash screen
and the console, and switches root into the final rootfs.

yoe-init does the update work itself. Signature checks (Ed25519), hashing
(SHA-256), and decompression (zstd) come from Zig's standard library, so the
initramfs needs no update engine, no OpenSSL, and no C libraries for updates.

The initramfs cpio is **compiled into the kernel image** via
`CONFIG_INITRAMFS_SOURCE`, producing a single bootable artifact (`vmlinuz` or
the platform's equivalent) that contains the kernel, yoe-init, and a minimal
userland. This trades independent init-vs-kernel updates for a simpler boot
story and removes the bootloader's need to load a separate initrd.

This spec covers: the update bundle format yoe will emit, the responsibilities
and interface of yoe-init (including disk initialization, installing updates,
the splash screen, and platform hooks), the per-machine configuration yoe
generates for it, the new yoe units and image type needed to assemble and embed
the initramfs, and the kernel-unit changes required to consume it. It does
**not** specify signing key management (separate spec), or the field-deploy/feed
delivery of bundles (the
[feed-server-and-deploy](https://github.com/yoebuild/yoe/blob/main/docs/specs/2026-04-30-feed-server-and-deploy.md)
spec is the closest neighbour and may extend to cover bundle distribution).

## Contents

| Document                                   | Covers                                                              |
| ------------------------------------------ | ------------------------------------------------------------------- |
| [Boot](boot.md)                            | Boot flow, decision tree, yoe-init responsibilities, platform hooks |
| [Updates](updates.md)                      | Bundle format, signing, installing an update, network updates       |
| [Disk initialization](disk.md)             | Target disk, layout check, provisioning, data partition             |
| [Configuration](configuration.md)          | `/etc/yoe-init.json` reference                                      |
| [Splash screen](splash.md)                 | Display access, screens, handoff to the rootfs                      |
| [Initramfs and kernel](kernel.md)          | Initramfs contents, embedding it in the kernel, supported kernels   |
| [Yoe changes](yoe-integration.md)          | Units, image type, kernel field, and bundle packaging in yoe        |
| [Alternatives considered](alternatives.md) | swupdate, RAUC, bootc, and the choice of Zig                        |
| [Roadmap](roadmap.md)                      | Implementation status, phases, open questions                       |

## Problem Frame

The yoe-distro updater is ~1 kLOC of shell driving busybox tools from an
initramfs. It works, and the design rationale (single image, no A/B, runs from
initramfs, kernel-only recovery) is sound and has served 10,000+ deployed units.
But it has the structural problems any large shell script in initramfs has:

- **Error paths are guesswork.** `if cmd; then …; fi` chains that span 20
  commands lose context on failure. The script's recovery is "drop to a rescue
  shell"; the _reason_ a partition couldn't be mounted rarely makes it to the
  console.
- **No signing.** Adding it to the shell script means bolting on openssl
  invocations and getting the failure semantics right.
- **Hard to test.** Shell + busybox + real block devices is the only
  reproducible test environment.

The work itself is small: find a bundle, check it, stream images to a partition
and a few files, and record what was installed. What makes it hard in shell is
error handling and the decision tree around it, not the individual steps. In a
language with errors as values and a standard library that covers SHA-256,
Ed25519, and zstd, each step is a library call and the decision tree becomes
ordinary, testable code. That code lives in initramfs where dynamic linking is a
tax. Zig fits: single static binary, `std.os.linux` covers
`mount`/`umount2`/`reboot` as direct syscalls, and errors-as-values for the
decision tree.

The final piece is **where the initramfs lives**. yoe today builds kernels as
units that produce `vmlinuz` and ships a separate rootfs image. For the update
story, the kernel + initramfs are operationally one artifact: they must version
together, the bootloader must always load both, and recovery means "kernel
boots, initramfs takes over." Embedding the initramfs cpio into the kernel image
via `CONFIG_INITRAMFS_SOURCE` makes this a single file the bootloader knows how
to load, removes a class of "bootloader loaded the wrong initrd" failures, and
lets boards with primitive bootloaders (raw uImage in NOR, U-Boot without
filesystem support) work without changes.

## Goals

- A bootable image that contains a kernel with an embedded initramfs which can
  install a yoe-built update bundle from USB, SD, or the data partition onto the
  target disk.
- A new yoe unit for yoe-init, statically linked against musl, no runtime
  dependencies.
- An update bundle format (`.yupd`), optionally signed, that yoe produces and
  yoe-init verifies and installs, using only Zig's standard library for
  signatures, hashes, and decompression.
- A new yoe image type (or extended `image` class) that assembles the initramfs
  cpio from a declared content set.
- A `kernel`-unit field that points at an initramfs source directory/cpio so the
  kernel build sets `CONFIG_INITRAMFS_SOURCE` and produces a kernel image with
  the initramfs embedded.
- yoe-init drives a documented boot decision tree (normal / update / rescue) and
  exits via `switch_root` for normal/update, drops to a shell for rescue.
- Progress and status appear on a splash screen on units with a display, and
  always on `/dev/console`.
- yoe-init checks the target disk against the machine's partition layout on
  every boot. It partitions a blank disk, adds missing partitions in free space,
  and repairs the data partition, formatting it when the machine's policy
  allows. A unit that can boot a yoe kernel can provision itself.
- Boot images (bootloader, kernel, dtb) are written only when they changed,
  which limits writes to the boot partition and shortens the window where an
  interrupted update leaves the unit unbootable. The rootfs is always written.
- An interrupted update never boots a partly written system. yoe-init records
  that an install is in progress before the first write, and on the next boot it
  retries the install, installs the recovery bundle, or enters rescue.
- Per-machine platform hooks run at defined boot stages.
- Optional signing, chosen per project. An unsigned project has a simple
  developer flow and suits products with low security needs. A project that
  configures a signing key gets units that accept only bundles signed with it.
  Every bundle is hash-checked in both modes.
- Distro-agnostic: the same update mechanism serves every distro yoe images ship
  (Alpine, Debian, Ubuntu). The initramfs is assembled from the same musl-based
  binaries regardless of the target rootfs's distro, and the rootfs is written
  as an opaque image; neither the `initramfs` image type nor `package_update()`
  may grow distro-specific assumptions. v1 requires a kernel that yoe builds
  from source (see [Supported kernels](kernel.md#supported-kernels)).

## Non-Goals

- A/B updates. Single-image, as in the current yoe-distro updater.
- Network updates inside the initramfs. An application in the rootfs downloads a
  bundle to the data partition and reboots; yoe-init installs it. See
  [Network updates](updates.md#network-updates).
- Bundle encryption. Bundles can be signed; they are not encrypted.
- Bootloader environment handling. Single-image updates do not switch slots, so
  there is no bootloader state to manage. A machine that needs an env write can
  do it in a `post-update` hook.
- Recovery without a working kernel. If the kernel does not boot, recovery is
  "reflash from a host." Same boundary as yoe-distro.
- Audio prompts (yoe-distro's espeak) and animated or themed splash screens. v1
  shows a static logo, a progress bar, and a status line.
- Resizing existing partitions or changing the layout of a deployed unit. v1
  creates missing trailing partitions, leaves existing ones as they are, and
  rejects a bundle built for a different layout; see
  [Open Questions](roadmap.md#open-questions).
- Stock distro kernels (Debian `linux-image-*`, Ubuntu `linux-image-generic`,
  Alpine `linux-lts`) in v1. See
  [Supported kernels](kernel.md#supported-kernels) for the planned distro-hook
  mode.

## References

- `yoe-init` source repo: <https://github.com/yoebuild/yoe-init>
- `updater.installer` source:
  <https://github.com/YoeDistro/yoe-distro/blob/master/sources/meta-yoe/recipes-support/updater/files/updater.installer>
- yoe-distro updater docs: <https://docs.yoedistro.org/updater.html>
- yoe-distro updater requirements:
  <https://github.com/YoeDistro/yoe-distro/blob/master/docs/updater.md>
- Ed25519 (RFC 8032): <https://www.rfc-editor.org/rfc/rfc8032>
- Zstandard (RFC 8878): <https://www.rfc-editor.org/rfc/rfc8878>
- DRM/KMS userspace API (dumb buffers, mode setting):
  <https://docs.kernel.org/gpu/drm-uapi.html>
- Kernel `CONFIG_INITRAMFS_SOURCE`:
  <https://www.kernel.org/doc/Documentation/filesystems/ramfs-rootfs-initramfs.txt>
- swupdate (considered): <https://github.com/sbabic/swupdate>
- Related yoe specs:
  [feed-server-and-deploy](https://github.com/yoebuild/yoe/blob/main/docs/specs/2026-04-30-feed-server-and-deploy.md),
  [flash-command](https://github.com/yoebuild/yoe/blob/main/docs/specs/2026-04-28-flash-command.md),
  [container-units](https://github.com/yoebuild/yoe/blob/main/docs/specs/2026-04-04-container-units.md).
