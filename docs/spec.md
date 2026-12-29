---
date: 2026-05-20
updated: 2026-12-28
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

---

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

---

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
  from source (see [Supported kernels](#supported-kernels)).

## Non-Goals

- A/B updates. Single-image, as in the current yoe-distro updater.
- Network updates inside the initramfs. An application in the rootfs downloads a
  bundle to the data partition and reboots; yoe-init installs it. See
  [Network updates](#network-updates).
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
  rejects a bundle built for a different layout; see Open Questions.
- Stock distro kernels (Debian `linux-image-*`, Ubuntu `linux-image-generic`,
  Alpine `linux-lts`) in v1. See [Supported kernels](#supported-kernels) for the
  planned distro-hook mode.

---

## Alternatives considered

### swupdate

[swupdate](https://github.com/sbabic/swupdate) was the original choice for the
update engine, with yoe-init as the coordinator that spawns `swupdate -i` and
reads its progress socket. As the design developed, yoe-init took over
partitioning, media discovery, version selection, progress display, hooks, and
recovery decisions. What remained for swupdate was parsing the bundle, checking
the signature and hashes, decompressing, and writing images, which Zig's
standard library covers directly. Keeping swupdate would have meant:

- **Size.** swupdate statically linked with OpenSSL, libconfig, and json-c would
  be the largest item in an initramfs that rides inside every kernel image.
- **Build work.** A from-source unit (swupdate is not packaged in Alpine) with
  five library dependencies, all built static against musl.
- **Two places for logic.** A libconfig `sw-description` per machine alongside
  yoe-init's own decisions and configuration.
- **Glue.** A hand-written client for the progress socket (the client library is
  LGPL), a `swupdate -c` pre-check before repartitioning, and an
  `/etc/sw-versions` file maintained so swupdate could skip unchanged boot
  images.

swupdate's remaining advantages are hawkBit/suricatta integration, bundle
encryption, and a format some teams already know. None are v1 requirements, and
the network update model in this spec does not need an updater in the initramfs.
If a project later needs `.swu` compatibility, yoe-init can learn to read the
format or hand off to swupdate for that case; see Open Questions.

### RAUC

[RAUC](https://rauc.io/) is built around A/B slot switching, runs in the full
rootfs, and reports progress over D-Bus. It fits neither the single-image design
nor an initramfs.

### bootc (boot and upgrade via container images)

[bootc](https://github.com/bootc-dev/bootc) makes the OS itself an OCI image:
`bootc upgrade` pulls a new tag, deploys it via ostree, reboots into it, and
rolls back on failure. It offers atomic A/B updates, OCI-layer signing, and
reuse of the container ecosystem for hosting and distribution.

Two structural requirements rule it out for v1:

- **systemd and ostree.** bootc assumes systemd as PID 1 and an ostree-committed
  rootfs with a read-only `/usr`. yoe's default image is Alpine with OpenRC, the
  unit-services contract
  ([2026-04-07-unit-services.md](https://github.com/yoebuild/yoe/blob/main/docs/specs/2026-04-07-unit-services.md))
  is OpenRC-shaped, and yoe has no ostree machinery today.
- **Registry pull.** bootc updates by pulling from an OCI registry. yoe's
  primary update target is a board that may have no network, which is the case
  update-from-USB is designed for.

bootc remains a possible yoe output once a systemd-based image variant exists:
the rootfs closure yoe already assembles is the right input to a
`bootc_image(...)` step. The
[deployable-containers spec](https://github.com/yoebuild/yoe/blob/main/docs/specs/2026-05-25-deployable-containers.md)
treats the OS as a producer of OCI images for application workloads; bootc,
where the host itself is the OCI image, belongs at this spec's layer.

### Why Zig (and not Go, C, or Rust)

yoe-init could plausibly be written in Go — the language yoe already maintains,
with u-root and gokrazy as precedent for Go as PID 1 in an initramfs — or in C
against the static musl toolchain every build container already ships, or in
Rust. Each was weighed:

- **Go.** A static Go binary starts at ~1.5–2 MiB before yoe-init does anything,
  against a budget where every megabyte rides inside every kernel image; and the
  runtime (GC, signal handling, scheduler) is more machinery than a PID-1
  decision tree needs in a crash-must-not-happen context.
- **C.** No new toolchain units, but no errors-as-values — the decision tree's
  main failure mode is exactly the lost-error-context problem the Problem Frame
  calls out in shell, and C shares it absent disciplined conventions. C would
  also need external libraries for Ed25519 and zstd.
- **Rust.** The strongest alternative. A static musl binary built with
  `panic = "abort"` and `opt-level = "z"` is comparable in size to Zig, release
  builds keep bounds checks, `Result` gives errors as values, and the language
  is stable. Ed25519, SHA-256, and zstd come from mature crates
  (`ed25519-dalek`, `sha2`, `zstd` or `ruzstd`), some independently audited. The
  costs are a rustc and cargo toolchain unit, a vendored crate tree that yoe
  must fetch and pin for offline, reproducible builds, and more third-party code
  in the trusted boot path. Zig keeps every dependency in one pinned standard
  library and ships as a single self-contained toolchain tarball, which suits a
  small PID 1. Rust remains the fallback if Zig's pre-1.0 churn proves too
  costly.
- **Zig.** Small static binaries, `std.os.linux` syscall coverage,
  errors-as-values for the decision tree, and Ed25519, SHA-256, zstd, JSON, and
  tar in the standard library. The accepted costs: a `zig` toolchain unit, a
  pre-1.0 version pin (see Open Questions). Zig cross-compiles to every target
  from one compiler, so the build runs on the host architecture and needs no
  compiler under QEMU.

---

## Architecture

### Boot flow

```
power-on
  └── bootloader (u-boot / extlinux / EFI)
        └── load kernel image  ──┐
                                 │  (initramfs embedded in vmlinuz)
                                 ▼
            kernel decompresses, mounts rootfs=tmpfs from embedded cpio,
            execve /init   ←── yoe-init, PID 1
                 │
                 ├── mount /proc /sys /dev; read /etc/yoe-init.json;
                 │   start servicing the watchdog;
                 │   start splash (DRM/KMS, fbdev fallback, or none)
                 │
                 ├── hooks: early
                 │
                 ├── probe /sys/class/block; wait for the target disk and
                 │   for removable media (USB, SD) still enumerating
                 │
                 ├── yoe-init-rescue file on removable media?   → rescue
                 │
                 ├── disk check (target disk vs. configured layout):
                 │     matches                                  → continue
                 │     trailing partitions missing (e.g. data)  → create them
                 │     blank or foreign, and a bundle on media
                 │       passes verification                    → partition disk
                 │     otherwise                                → rescue
                 │   then fsck and mount data; if unrecoverable,
                 │   format it or enter rescue, per machine policy
                 │
                 ├── decision tree:
                 │     1. install-in-progress record on data?
                 │          same bundle still available         → update
                 │          verified recovery bundle on data    → update
                 │          otherwise                           → rescue
                 │     2. verified bundle newer than the installed
                 │        version on USB / SD / data partition?  → update
                 │     3. rootfs partition present and clean?    → boot
                 │     4. verified recovery bundle on data?      → update
                 │     else                                     → rescue
                 │
                 ├── (update path)
                 │     hooks: pre-update (a failure cancels the update)
                 │     record the install as in progress;
                 │     write rootfs, reset the overlay, then changed boot
                 │     files, then changed bootloader regions; record the
                 │     installed version and clear the in-progress record;
                 │     show progress on the splash and console.
                 │     hooks: post-update
                 │     on success: if the bundle came from removable media,
                 │     ask for it to be removed; reboot if the bundle wrote
                 │     boot images; fall through to boot for rootfs-only
                 │     updates.
                 │     on failure: rescue.
                 │
                 ├── (boot path)
                 │     fsck rootfs partition, mount it,
                 │     mount overlay (lower=rootfs ro, upper=data/overlay,
                 │     work=data/work) at /newroot,
                 │     bind data at /newroot/data, boot at /newroot/boot,
                 │     mount /proc /sys /dev /run into /newroot,
                 │     hooks: pre-switch-root; release the display,
                 │     delete the initramfs contents,
                 │     switch_root into /newroot, execve /sbin/init
                 │
                 └── (rescue path)
                       show the reason on the splash and console,
                       execve /bin/sh on /dev/console
```

The update branch is version-gated. The bundle manifest's `version` is the
canonical version source. yoe-init records the installed version on the data
partition after a successful install and takes the update branch only when the
candidate is strictly newer than what is installed. This one rule provides
idempotence (media left inserted does not re-flash on every boot), correct
selection among multiple bundles, and protection against installing an older
bundle by accident. A bundle staged in `/data/update/` is scanned like removable
media.

Versions compare component by component: split on `.` and compare the components
as integers, with missing components counting as zero (`1.10` is newer than
`1.9`, and `1.4` equals `1.4.0`). A suffix after `-` marks a pre-release, which
is older than the same version without one (`1.4.2-rc1` is older than `1.4.2`);
two suffixes compare as strings.

Version gating prevents accidental downgrades and is not a security boundary.
The record lives on the data partition, so formatting data or removing the
record resets it. A deliberate downgrade uses a bundle whose manifest sets
`"allow_downgrade": true`. Rollback protection that holds against a party with
access to the rootfs needs a store outside the data partition; see Open
Questions.

While an install-in-progress record exists, yoe-init does not boot the rootfs;
see [Installing an update](#installing-an-update).

The recovery bundle (`/data/recovery/`) is the exception to version gating. It
is installed only when the rootfs is missing or fails its check, so a unit with
a corrupt rootfs can repair itself without media, as in the yoe-distro updater.

A bundle that wrote kernel/dtb images to the boot partition always ends in a
reboot — the in-memory kernel must never `switch_root` into a rootfs staged for
a newer kernel (`/lib/modules` would mismatch). Fall-through to boot without a
reboot is permitted only for updates that wrote the rootfs alone.

### Update bundle

A bundle is a tar archive (ustar) named `<name>-<version>.yupd`:

```
manifest.json            # first entry: what to install, and how
manifest.sig             # signed bundles only: Ed25519 signature over manifest.json
rootfs.ext4.zst          # rootfs image, zstd-compressed
boot/Image               # kernel, written to the boot partition
boot/<board>.dtb         # device tree, written to the boot partition
bootloader/<file>        # optional, written at a raw disk offset
```

The manifest and, in a signed bundle, the signature come first so yoe-init can
check them before reading any image data. Tar keeps the format readable with
standard tools and is handled by Zig's `std.tar` and Go's `archive/tar`. The
ustar size field limits each entry to 8 GiB.

**Manifest.** yoe generates it from the machine definition:

```json
{
  "format": 1,
  "machine": "beagleplay",
  "version": "1.4.2",
  "layout": "…",
  "images": [
    {
      "file": "rootfs.ext4.zst",
      "target": { "partition": "rootfs" },
      "compression": "zstd",
      "size": 183500800,
      "install_size": 2147483648,
      "sha256": "…"
    },
    {
      "file": "boot/Image",
      "target": { "file": "Image" },
      "size": 21233664,
      "sha256": "…"
    },
    {
      "file": "boot/k3-am625-beagleplay.dtb",
      "target": { "file": "k3-am625-beagleplay.dtb" },
      "size": 65536,
      "sha256": "…"
    }
  ]
}
```

- `target` is one of:
  - `partition`: write the image to the whole partition with that label.
    yoe-init resolves the label through its configuration to a partition on the
    target disk, so a partition with the same name on other media is never
    written, and MBR disks need no labels.
  - `file`: write a file at that path in the boot partition. The path is
    relative and may not contain `..`.
  - `raw`: write at a byte `offset`, for bootloaders at fixed locations (for
    example `{ "raw": { "offset": 32768 } }`). An optional `device` of `boot0`
    or `boot1` selects an eMMC boot hardware partition instead of the target
    disk; yoe-init clears its `force_ro` flag for the write and sets it again
    afterwards. On the target disk, a raw region that overlaps the partition
    table or any partition is rejected.
- `size` and `sha256` describe the bytes stored in the bundle. `install_size` is
  the size after decompression, checked against the partition before writing. It
  is omitted for uncompressed images, where it equals `size`.
- Only `partition` images may be compressed. Boot files and bootloader regions
  are stored as is, so their `sha256` also identifies the installed content.
- `machine` must equal the machine in `/etc/yoe-init.json`; bundles for another
  machine are rejected.
- `layout` identifies the partition layout the bundle was built for: yoe hashes
  the machine's partition table type and partition list and writes the result to
  both the manifest and `/etc/yoe-init.json`. yoe-init rejects a bundle whose
  `layout` differs from its own, so an update cannot install a kernel that
  expects a different disk layout than the one it will boot on. Moving a unit to
  a new layout means provisioning it again from removable media.
- `allow_downgrade` (optional, default `false`) permits installing a version
  older than the installed one.
- A bundle is complete: it carries every image the machine needs, so the same
  bundle updates a running unit and provisions a blank one.

**Signature.** Signing is optional. In a signed bundle, `manifest.sig` is a
64-byte Ed25519 signature over the exact bytes of `manifest.json`. Because the
manifest holds the SHA-256 of every image, one signature covers the whole
bundle. An unsigned bundle has no `manifest.sig` entry.

Trusted public keys live in the initramfs at `/etc/yoe-init/keys/*.pub` (32
bytes each), and their presence sets the policy:

- **No keys.** yoe-init accepts a bundle without checking a signature, and
  ignores `manifest.sig` when one is present. It logs one line on the console at
  boot saying that unsigned updates are accepted.
- **One or more keys.** A bundle is accepted only when a trusted key verifies
  its signature, and an unsigned bundle is rejected. Allowing several keys gives
  the signing spec a way to rotate keys without a flag day.

The policy has no other switch. Nothing on the kernel command line, on removable
media, or on the data partition changes it. The keys are part of the initramfs
inside the kernel image, so the policy changes only when a different kernel is
installed.

In both modes yoe-init checks every image against its SHA-256 in the manifest,
so a corrupt or truncated bundle is rejected. In this spec a **verified** bundle
is one that passes the hash checks and, on a unit with trusted keys, the
signature check.

**Compression.** zstd decompresses quickly on small SoCs and is in Zig's
standard library. yoe compresses with a window of at most 8 MiB so yoe-init's
decompression buffer stays bounded.

**Choosing a mode.** Unsigned is the default. A bundle can be built on any
machine with no key to share, which keeps the developer flow simple and suits
products with low security needs. On an unsigned unit, anyone who can place a
bundle on removable media or in `/data/update/` can install software, so a
network update is as trustworthy as its download.

A project turns signing on by configuring a signing key in yoe. yoe then signs
every bundle and puts the public key in the initramfs. A fielded unsigned unit
moves to signed updates by installing one such bundle: the new kernel carries
the key, and from the next boot the unit accepts only signed bundles. Signing
key management is out of scope here and has its own spec.

### Installing an update

**Selection.** yoe-init lists `*.yupd` on each location in `update.search`,
sorted newest first by the version in the file name. For each candidate it reads
the manifest and signature, verifies them, checks the machine and layout, and
compares the manifest version with the installed version. The first candidate
that passes is installed. A candidate that fails is reported with its reason and
skipped.

**Pre-verification.** Before writing anything, yoe-init reads the whole bundle
once and checks every image's SHA-256. A corrupt file on a USB drive is then
rejected before the rootfs is touched. It costs one extra read of the bundle;
`update.preverify` can turn it off for slow media where the trade-off favors
speed. With it off, a corrupt image is detected only after the rootfs has been
overwritten, and the unit then depends on the recovery bundle or rescue.
Pre-verification always runs before a repartition, whatever the setting.

**Write order.** An interruption at any step leaves a unit that completes the
install or recovers on the next boot, and never boots a partly written system:

1. **Mark.** Write `/data/yoe-init/installing.json` with the bundle's version
   and manifest hash, then `fsync`.
2. **Rootfs.** Stream the image through SHA-256 and zstd to the rootfs
   partition, then `fsync`. The rootfs is always written.
3. **Overlay.** Remove the overlay upper and work directories on data. Edits
   made on top of the old rootfs would otherwise hide files in the new one.
   Persistent application state belongs in `/data`, outside the overlay; a
   machine that needs to keep the overlay sets `update.overlay` to `keep`.
4. **Boot files.** For each `file` image, hash the installed file; skip it if
   the hash matches. Otherwise write `<name>.new`, `fsync`, rename it over the
   old file, and `fsync` the directory.
5. **Bootloader regions.** For each `raw` image, read back the same length at
   the offset and skip it if the hash matches. Otherwise write and `fsync`.
6. **Commit.** Write the installed version to `/data/yoe-init/installed.json`
   (via a temporary file and rename), then remove `installing.json`. Remove the
   bundle if it came from `/data/update/`.

While `installing.json` exists, yoe-init does not boot the rootfs. On the next
boot it installs the same bundle again if it is still available (matched by
manifest hash), otherwise the recovery bundle, and otherwise enters rescue. This
covers media removed during an update, and the interval in which the new rootfs
is written while the old kernel is still on the boot partition.

FAT has no journal, so replacing a file on the boot partition is not atomic
across a power loss, and the kernel and device tree are separate files. Skipping
unchanged files keeps that interval short and rare. If power is lost inside it
and the kernel no longer loads, recovery is a reflash from a host, the boundary
the Non-Goals set.

Comparing installed content by hash means yoe-init needs no record of what is on
the boot partition; a freshly partitioned disk simply has nothing that matches.

**Progress.** yoe-init weights each image by its installed size and reports
progress, the current image, and the result on the splash and console.

### Network updates

An application in the rootfs downloads a bundle to `/data/update/` under a
temporary name, renames it to `<name>-<version>.yupd` when the download is
complete, and reboots. On the next boot yoe-init finds it, installs it, and
removes it after the commit. A staged bundle that fails verification is also
removed, so it is not checked again on every boot.

yoe-init writes the outcome of each update attempt (version, result, and reason)
to `/data/yoe-init/status.json`, where the application can read it after boot.

The same yoe-init binary is also installed in the rootfs as a command-line tool,
so the application can run `yoe-init verify <bundle>` before it reboots. The
rootfs carries the same public keys in `/etc/yoe-init/keys/`, so `verify`
applies the same policy as the initramfs.

### yoe-init responsibilities

A single static binary,
`zig build -Dtarget=<arch>-linux-musl -Doptimize=ReleaseSmall`. Source lives at
<https://github.com/yoebuild/yoe-init>; the binary lives in the initramfs at
`/init`. The build cross-compiles from the host architecture, as yoe's Go units
do. Responsibilities:

- **Early boot fixups.** `mount /proc`, `/sys`, `/dev` (devtmpfs); set console;
  configure kernel log level. All via `std.os.linux` syscalls.
- **Configuration.** Read `/etc/yoe-init.json`, generated by yoe for the
  machine. See [Configuration](#configuration).
- **Block-device probing.** Enumerate `/sys/class/block`, filter to candidate
  media (USB sd*, mmcblk*, etc.), read partition labels and filesystem
  signatures with a hand-rolled superblock probe for the filesystem types in use
  (ext4, FAT, exFAT). Wait for the target disk (`disk.wait_s`) and for removable
  media that is still enumerating (`update.media_wait_s`).
- **Disk initialization.** Check the target disk's partition table against the
  configured layout, create what is missing, and repair or format the data
  partition. See [Disk initialization](#disk-initialization).
- **Decision tree.** Above. Each branch is a function returning `!ExitMode` so
  error context is preserved up to the rescue handler.
- **Update installation.** Select, verify, and install bundles. See
  [Installing an update](#installing-an-update).
- **Overlay + switch_root.** `mount` overlayfs with the right lower/upper/work
  dirs and with `index`, `metacopy`, `redirect_dir`, and `xino` off, which
  overlayfs requires when the lower tree changes between mounts. Move-mount
  `/proc`/`/sys`/`/dev`/`/run`, delete the initramfs contents to free their
  memory, `chdir` to `/newroot`, `mount("/newroot", "/", MS_MOVE)`,
  `chroot(".")`, `execve("/sbin/init", …)`.
- **Splash and console output.** Every status message and progress update goes
  to `/dev/console` and, when a display is present, to the splash screen. See
  [Splash screen](#splash-screen).
- **Platform hooks.** Run per-machine scripts at defined stages. See
  [Platform hooks](#platform-hooks).
- **Media removal prompt.** After a successful update from removable media, ask
  for the media to be removed and wait until the device disappears from
  `/sys/block` or `update.wait_for_removal_s` passes (`0` disables the wait).
  Version gating already prevents a reinstall if the media stays in, so the
  prompt only improves the experience; it does not affect safety.
- **Rescue.** Show the reason on the splash and console, then
  `execve("/bin/sh", …)` on the console. The shell is busybox from Alpine.
- **Watchdog.** When `watchdog.device` is set, yoe-init opens it, sets the
  timeout, and services it as work progresses (each block written, each pass of
  a wait loop), so a long update is not reset and a stalled yoe-init still is.
  The watchdog stays armed across `switch_root`; the rootfs takes over within
  the timeout. Before the rescue shell starts, yoe-init stops the watchdog where
  the driver allows it.
- **PID 1 duties.** Reap exited children (hooks, `e2fsck`, `mke2fs`). The kernel
  panics when PID 1 exits, so a Zig panic or an unhandled error goes to the
  rescue handler instead.

yoe-init depends only on the kernel ABI. The busybox shell and the filesystem
tools are separate binaries in the initramfs.

**Threat-model boundary.** Physical console access is assumed equivalent to
device compromise — the standard embedded posture — so the rescue shell grants
no privilege an attacker with the device in hand does not already have, and the
rescue trigger (a file named `yoe-init-rescue` in the root of removable media)
rides on the same assumption. Signature checks, where a project enables them,
protect against bundles from untrusted sources, not against an attacker who can
replace the kernel; extending trust to the kernel is the bootloader's job
(verified boot). Deployments where the physical-access assumption fails
(publicly reachable consoles or USB ports) need a hardening pass that is out of
scope for v1.

**Trajectory.** In this spec yoe-init is initramfs-scoped and always hands off
to `/sbin/init`. It is a candidate seed for a broader yoe init / service
supervisor role later, but v1 makes no design commitments to that future beyond
what falls out naturally: the binary stays self-contained and depends only on
the kernel ABI.

### Configuration

yoe generates `/etc/yoe-init.json` for each machine from its `partition()`
definitions and machine fields, and installs it into the initramfs. JSON keeps
the parser in Zig's standard library. Example:

```json
{
  "machine": "beagleplay",
  "console": "ttyS2",
  "disk": {
    "match": "mmcblk0",
    "wait_s": 10,
    "table": "gpt",
    "layout": "…",
    "data_on_failure": "format",
    "partitions": [
      { "label": "boot", "size": "128M", "fs": "vfat", "role": "boot" },
      { "label": "rootfs", "size": "2G", "fs": "ext4", "role": "rootfs" },
      { "label": "data", "size": "fill", "fs": "ext4", "role": "data" }
    ]
  },
  "update": {
    "search": ["removable", "data"],
    "media_wait_s": 5,
    "media_settle_ms": 500,
    "preverify": true,
    "overlay": "reset",
    "wait_for_removal_s": 60
  },
  "watchdog": {
    "device": "/dev/watchdog0",
    "timeout_s": 60
  },
  "splash": {
    "enabled": true,
    "background": "#000000",
    "rotation": 0,
    "display_wait_s": 2
  }
}
```

- `console` is optional. Without it, yoe-init writes to `/dev/console`, which
  follows the kernel's `console=` setting.
- `disk.match` is a kernel device name or a substring of the device's sysfs
  path. A sysfs path such as `platform/<controller>/mmc_host` is more stable
  than an `mmcblk` index, which can change with probe order. It must select
  exactly one disk; if it selects none or several, yoe-init enters rescue.
- `disk.wait_s` bounds how long yoe-init waits for the target disk to appear,
  since storage drivers may probe after `/init` starts.
- `disk.layout` is the layout hash that bundle manifests must match; see
  [Update bundle](#update-bundle).
- `disk.data_on_failure` is `format` or `rescue`; see
  [Disk initialization](#disk-initialization).
- `size` accepts `K`, `M`, `G` suffixes; `fill` (last partition only) takes the
  rest of the disk.
- `role` tells yoe-init what each partition is for. Exactly one each of `boot`,
  `rootfs`, and `data` is required.
- `update.search` lists where to look for bundles: `removable` (the root of each
  USB or SD filesystem) and `data` (`/data/update/`).
- `update.media_wait_s` bounds the wait for removable media. USB storage often
  appears a few seconds after `/init` starts. yoe-init waits only while a USB or
  SD device is present whose block device has not appeared yet, so a unit with
  nothing plugged in boots without delay.
- `update.media_settle_ms` is how long after it starts yoe-init gives a USB host
  controller to report a device that is plugged in. It applies only on units
  with a USB host controller. The default is 500.
- `update.overlay` is `reset` (remove the overlay when the rootfs is rewritten)
  or `keep`.
- `watchdog` is optional. Without it, yoe-init leaves the watchdog alone.

### Disk initialization

yoe-init reads and writes GPT and MBR partition tables itself. It must read the
table on every boot anyway, and writing one is small (protective MBR, header,
entries, CRC32 from Zig's standard library), which keeps `sfdisk` and its
libraries out of the initramfs.

**Target disk.** The device selected by `disk.match`. It is the only device
yoe-init partitions, formats, or writes images to, and it is never scanned for
bundles. Every other USB or SD device is update media and is only read. On a
board that boots from an SD card or a USB drive, that device is the target.

**Layout check.** The table matches when the partition count, order, and labels
(GPT names; partition order and type for MBR) agree with the config. When the
primary GPT is damaged and the backup is valid, yoe-init restores the primary
from the backup before it judges the layout.

| Target disk state                                                | Action                                                                                                                  |
| ---------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------- |
| Matches                                                          | None                                                                                                                    |
| Matches, sizes differ from the config                            | Use as is; log a warning                                                                                                |
| Leading partitions match; trailing ones (typically data) missing | Create the missing partitions in free space after the last one and format them                                          |
| No partition table, or a layout that does not match              | Repartition only if a bundle on removable media passes verification; the update path then installs it. Otherwise rescue |

The last rule matters because repartitioning erases the rootfs: yoe-init
repartitions only when it already holds a verified bundle that can make the unit
bootable again. This is the provisioning path for production: boot a yoe kernel
from removable media on a blank unit, and it partitions and installs itself.

A disk image written to a larger disk has its backup GPT where the image ended.
Before it creates trailing partitions, yoe-init moves the backup GPT to the end
of the disk so that `fill` can use all of the free space.

**Data partition.** After the layout check, yoe-init mounts data. A partition
that yoe-init created on this boot is formatted with `mke2fs` directly. For an
existing partition, if the mount fails yoe-init runs `e2fsck -p` and retries. If
it still does not mount, `disk.data_on_failure` decides:

- `format` (default): run `e2fsck -y`, retry, and format the partition with
  `mke2fs` if it still does not mount. The unit recovers unattended, and the
  data may be lost.
- `rescue`: leave the partition untouched and enter rescue. This suits products
  where the data matters more than unattended recovery, or where the partition
  is not plain ext4 (an encrypted volume, for example).

The data partition is where user data lives, so the reason for every format is
shown on the splash and console, never silent. Formatting data also removes the
installed-version record and the recovery bundle, so a bundle left on removable
media is installed again on that boot.

The boot partition is formatted only as part of a repartition. The rootfs is
written by every update and checked with `e2fsck` on the boot path.

### Splash screen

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

**Handoff.** Before `switch_root`, yoe-init restores `KD_TEXT` and closes the
DRM file descriptor, which releases DRM master so the application or compositor
in the rootfs can take the display. The kernel removes the splash framebuffer at
that point; see Open Questions.

### Platform hooks

Machines can add executable scripts to `/etc/yoe-init/hooks/<stage>/` in the
initramfs. yoe-init runs them in lexical order with `/bin/sh` at these stages:

| Stage             | Runs                                      |
| ----------------- | ----------------------------------------- |
| `early`           | After `/proc`, `/sys`, `/dev` are mounted |
| `pre-update`      | Before the first image is written         |
| `post-update`     | After the installed version is committed  |
| `pre-switch-root` | After `/newroot` is assembled             |

Hooks receive `YOE_INIT_STAGE`, `YOE_INIT_DISK` (the target device; empty at
`early`, which runs before the disk is found), and, for `pre-switch-root`,
`YOE_INIT_NEWROOT`. Output goes to the console. Each hook has a 30-second limit,
after which yoe-init stops it and counts it as failed. A failed hook is logged
and boot continues, with one exception: a failed `pre-update` hook cancels the
update before anything is written, and yoe-init continues down the decision
tree. A machine can use this to decline an update on low battery, for example.

### Initramfs contents

```
/init                    # yoe-init, statically linked
/bin/sh                  # busybox (from module-alpine)
/bin/busybox             # busybox itself
/usr/sbin/e2fsck         # e2fsprogs (from module-alpine); busybox's fsck
                         # applet only dispatches to an external fsck.<type>
/usr/sbin/mke2fs         # e2fsprogs; formats data and rootfs
/usr/sbin/mkfs.vfat      # dosfstools; formats boot when repartitioning
/etc/yoe-init.json       # machine configuration (generated by yoe)
/etc/yoe-init/keys/      # trusted Ed25519 public keys; empty when unsigned
/etc/yoe-init/hooks/     # platform hooks, per stage
/etc/yoe-init/logo             # splash logo (YLG1 header, BGRA pixels)
/lib/...                 # musl and the libraries Alpine's e2fsprogs links
/dev, /proc, /sys, /run  # empty mount points
/newroot                 # mount point for final rootfs
```

Alpine's e2fsprogs is dynamically linked, so `/lib` carries the musl loader and
e2fsprogs' libraries. A static e2fsprogs unit can remove them later.

Target size: under 2 MiB compressed. Re-baseline once busybox, e2fsprogs, and
its libraries are measured.

### Kernel-embedded initramfs

The kernel build consumes the initramfs via these `.config` options:

```
CONFIG_BLK_DEV_INITRD=y
CONFIG_INITRAMFS_SOURCE="<path-to-cpio>"
CONFIG_INITRAMFS_COMPRESSION_ZSTD=y    # or _XZ=y
CONFIG_RD_ZSTD=y                       # the matching decompressor
```

yoe builds an uncompressed cpio and the kernel build compresses it. One kernel
setting then selects both the compressor and the decompressor, and the cpio's
content hash does not depend on a compressor version. yoe's image assembler
writes the cpio itself, since `gen_init_cpio` is coupled to the kernel tree. The
resulting `vmlinuz` is the only boot artifact; the bootloader does not load a
separate `initrd`.

Cache implications: the kernel unit's hash now depends on the initramfs cpio's
content hash. Any change in yoe-init, busybox, or the configuration re-builds
the kernel. This is correct and unavoidable for embedded initramfs; it's the
cost of the single-artifact property. Mitigation: the initramfs unit produces a
cpio whose name encodes the content hash, so unchanged inputs produce an
unchanged cpio path, and the kernel's content-addressed cache key stays stable.
This requires a reproducible cpio: yoe writes entries in sorted order with fixed
timestamps, owners, and inode numbers.

### Supported kernels

The embedded initramfs requires a kernel that yoe builds from source, so it can
set `CONFIG_INITRAMFS_SOURCE`. This covers the cases yoe-init is designed for:

| Kernel                                                                               | Distros                                                | v1        |
| ------------------------------------------------------------------------------------ | ------------------------------------------------------ | --------- |
| yoe `linux` unit                                                                     | Alpine by default; any distro whose machine selects it | Supported |
| Board kernels (`linux-rpi5`, `linux-beagleplay`, …)                                  | All                                                    | Supported |
| Stock distro kernels (`linux-image-amd64/arm64`, `linux-image-generic`, `linux-lts`) | Debian, Ubuntu, Alpine                                 | Future    |

A kernel used with yoe-init must build in the drivers yoe-init needs: target
storage, USB mass storage, ext4, vfat, exFAT, overlayfs, the watchdog driver
when one is configured, and the display driver when the unit has a screen. The
initramfs then carries no kernel modules and does no hardware detection. Images
using a yoe-built kernel leave out the distro's initramfs generator
(`initramfs-tools`, dracut, `mkinitfs`), so no second initrd is produced.

**Future: distro-hook mode for stock kernels.** Stock kernels are prebuilt and
often signed, so the initramfs cannot be embedded, and most of the drivers
yoe-init needs are loadable modules. Instead of replacing the distro's initramfs
generator, yoe-init would run inside the initrd it already builds:

- An initramfs-tools hook (`/etc/initramfs-tools/hooks/`, using `copy_exec`) or
  a dracut module (`module-setup.sh`) adds yoe-init, its keys, and the
  configuration to the distro's initrd.
- The kernel command line sets `rdinit=/yoe-init`, so yoe-init runs as PID 1 in
  place of the distro's init script.
- The distro generator continues to choose kernel modules, and yoe-init uses the
  `modprobe` and `udevadm` already in the initrd for module loading and device
  discovery.
- When the kernel changes, the generator rebuilds the initrd and the hook adds
  yoe-init again.

This mode differs from the embedded mode in these ways:

- The initrd is a separate file in `/boot` that the bootloader loads alongside
  the kernel. The bundle ships both, and each is compared by hash like any boot
  file.
- The initramfs is larger, since it carries the distro's modules and tools.
- yoe-init depends on each generator's file layout, which differs between
  initramfs-tools and dracut and can change between releases.
- On-device kernel upgrades through the package manager write the boot partition
  outside the bundle flow. The rootfs must mount `/boot` read-only or hold the
  kernel packages, so kernels change only through updates.

---

## Yoe changes

### New units

| Unit         | Module                        | Purpose                                                                                                                                                                                                                                                                                                                        |
| ------------ | ----------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `zig`        | `module-core` (toolchain)     | The Zig compiler, run on the host architecture. Alpine packages zig for aarch64 and x86_64, which covers every build host; target architectures (armv7, riscv64, and others) are reached by cross-compiling, so no compiler is needed for them                                                                                 |
| `yoe-init`   | `module-core`                 | The yoe-init source tree ([yoebuild/yoe-init](https://github.com/yoebuild/yoe-init)); builds with `zig build -Dtarget=…` in the host-architecture container (`container_arch = "host"`, as `go_binary` does). Produces a single static binary, installed as `/init` in the initramfs and as `/usr/sbin/yoe-init` in the rootfs |
| `busybox`    | `module-alpine` (passthrough) | Already in Alpine                                                                                                                                                                                                                                                                                                              |
| `e2fsprogs`  | `module-alpine` (passthrough) | e2fsck for the boot path's rootfs check (busybox's fsck applet only dispatches to an external checker); mke2fs for formatting data and rootfs                                                                                                                                                                                  |
| `dosfstools` | `module-alpine` (passthrough) | mkfs.vfat for formatting the boot partition after a repartition                                                                                                                                                                                                                                                                |

`yoe-init` is the first non-trivial Zig unit; v1 inlines the build steps in the
unit.

### New image type: `initramfs`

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

### Machine configuration and splash assets

yoe generates `/etc/yoe-init.json` (see [Configuration](#configuration)) from
the machine's `partition()` definitions and new machine fields for the target
disk match, data policy, watchdog, console, and splash settings, and injects it
into the initramfs. When the project configures a signing key, its public key
goes to `/etc/yoe-init/keys/` in the initramfs and the rootfs; otherwise that
directory is empty. The project supplies the splash logo as a PNG; yoe converts
it to raw BGRA at build time. Machines add platform hooks as files injected
under `/etc/yoe-init/hooks/<stage>/`.

### Kernel-unit extension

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

### Bundle packaging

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

### Documentation

yoe-init documentation lives in this repo; yoe's docs link here.

- `docs/updater.md` — replaces and supersedes any prior updater doc; describes
  the boot and update flow, the bundle format, how to bring up a new machine,
  and the signed and unsigned modes.
- `docs/initramfs.md` — how the initramfs image type works, what goes in it, how
  to extend it (e.g., for board-specific firmware blobs).
- In yoe: the `kernel` unit reference doc gains the `initramfs = …` field; the
  flag is marked `(planned)` until the kernel-unit extension lands.

---

## Phasing

Implementation status: phases 1 to 5 are built and run under QEMU x86_64 with
Alpine images. Phase 6 is open: no real board has booted through yoe-init yet,
and the documents named under Documentation are still to be written. Where the
implementation differs from the plan below: yoe computes the layout hash, and
builds the initramfs as an ordinary unit and not as an image type.

Not yet exercised: the `/dev/fb0` fallback, `raw` targets on eMMC boot
partitions, and any display other than QEMU's.

### Phase 1 — initramfs assembly and embed

- Land `zig` unit (Alpine binary).
- Write a stub yoe-init that does: probe, mount basics, print "hello", drop to
  busybox shell. No update, no overlay, no switch_root yet.
- Land `initramfs` image type. Bundle yoe-init + busybox.
- Extend kernel unit with `initramfs = …`. Produce a single `vmlinuz` with the
  cpio embedded.
- Boot it under QEMU on the e2e project. Verify the shell drops on console.

**Exit criterion:** `yoe build qemu-x86-image` produces a kernel that boots to
busybox under QEMU, with no separate initrd.

### Phase 2 — switch_root into rootfs

- Extend yoe-init: read `/etc/yoe-init.json`, probe the target disk, check the
  layout, create a missing data partition, fsck and mount rootfs and data,
  overlay, switch_root.
- Service the watchdog, reap children, and route panics to rescue.
- Generate `/etc/yoe-init.json` from the qemu-x86 machine definition.
- Update e2e qemu-x86 machine to boot via the embedded initramfs instead of the
  current direct rootfs mount.

**Exit criterion:** e2e qemu-x86 reaches its normal userspace (login prompt) via
the new initramfs, and a disk image without a data partition gains one on first
boot.

### Phase 3 — update bundles

- Build the `package_update()` builtin; produce an unsigned `.yupd` from the
  qemu-x86 image.
- Extend yoe-init: scan removable media and `/data/update/`, verify hashes,
  version-gate against the installed version, write images in the specified
  order under the in-progress record, skip unchanged boot files, commit, and
  reboot.
- Install the recovery bundle when the rootfs is missing or corrupt.
- Partition a blank target disk when a verified bundle is on removable media.
- Prompt for media removal after an update from removable media.
- Add `yoe-init verify` for use from the rootfs.

**Exit criterion:** boot the QEMU machine with `-drive` pointing at a
bundle-bearing virtual USB; yoe-init detects it, writes the rootfs, reboots, and
comes up on the new rootfs. The same flow, started with a blank virtual target
disk, partitions it and installs. A bundle with one corrupted byte is rejected
before anything is written. An update interrupted by removing the media or
cutting power does not boot the partly written rootfs, and completes when the
media returns.

### Phase 4 — splash and platform hooks

- DRM/KMS splash with the built-in font, progress bar, and screens; `/dev/fb0`
  fallback; VT graphics mode and handoff.
- Platform hooks at the four stages.

**Exit criterion:** QEMU with `-device virtio-gpu` shows the logo at boot and
progress during an update, the splash releases the display before `switch_root`,
and a test hook runs at each stage.

### Phase 5 — signing

- Add a project setting for the signing key; `package_update()` signs the
  manifest, and yoe puts the public key in the initramfs and the rootfs.
- Extend yoe-init: when trusted keys are present, require a valid
  `manifest.sig`; when none are, log the unsigned notice.
- Key management per the signing spec; document key generation, deploy, and
  rotation.

**Exit criterion:** a unit built with a key installs a bundle signed with it,
and rejects an unsigned bundle and a bundle signed with an unknown key before
anything is written. A unit built without keys installs an unsigned bundle, and
moves to signed updates by installing a signed bundle whose kernel carries a
key.

### Phase 6 — rescue UX, real hardware

- Bring up one real board (likely a Raspberry Pi from `module-rpi`).
- Move the documentation out of `(planned)`.

**Exit criterion:** the real board boots the embedded-initramfs kernel from its
standard bootloader and applies a bundle from USB end-to-end, coming up on the
new rootfs.

---

## Open Questions

- **Zig version pin.** Zig is pre-1.0; std-lib shape changes between releases.
  Pin to a specific Zig version per branch; bump deliberately. Decide whether
  the `zig` unit pulls Alpine's `zig` (which version?) or pins upstream
  tarballs.
- **`zig.star` class.** A `zig_build()` class (wrapping the `zig build`
  invocation, vendor-dir handling, and the mapping from yoe architecture names
  to Zig target triples) is deferred until a second Zig unit appears; one
  consumer doesn't justify the abstraction.
- **Initramfs as a yoe `image` mode vs. a new type.** Lean separate; revisit
  once the second cpio-style artifact appears.
- **zstd decompression speed.** Measure Zig's `std.compress.zstd` on a small SoC
  against the media write speed. If decompression is the bottleneck, run it on a
  second thread or use a lower compression level.
- **Seamless display handoff.** Closing the DRM file descriptor removes the
  splash framebuffer, so the display may go blank or show fbcon between
  `switch_root` and the first frame from the rootfs. Options include leaving the
  descriptor open across `switch_root` for the rootfs to inherit, or having the
  rootfs application redraw the logo first.
- **Growing partitions and layout changes.** yoe-distro's updater could
  repartition when rootfs is too small, keeping data where possible. v1 only
  warns on size mismatch and rejects bundles built for another layout. Growing
  rootfs requires moving or shrinking data, which risks user data; a later
  version may support it when data is empty or can be copied to the new layout.
- **Distro-hook mode scope.** When stock kernel support is added, decide whether
  to support both initramfs-tools and dracut or only the default generator for
  each distro release, and how yoe-init locates `modprobe` and `udevadm` inside
  each generator's initrd.
- **Overlay reset granularity.** v1 removes the whole overlay when the rootfs is
  rewritten. Decide whether selected paths (SSH host keys, network
  configuration) should survive, or whether those always belong in `/data`.
- **Rollback protection.** The installed-version record on data stops accidental
  downgrades only. Decide whether production units need a record that survives a
  data format and resists changes from the rootfs (eMMC RPMB, a bootloader
  variable), and how `allow_downgrade` bundles are authorized.
- **Removable media wait.** Measure how long USB enumeration takes on real
  boards once `/init` starts, and whether "a device is present without a block
  device" detects every case, including hubs that are still enumerating.
- **Building without libc.** Zig's standard library makes Linux syscalls
  directly, so yoe-init may not need musl at all. Compare size and behavior of a
  `-linux-none` build with the musl build in phase 1.
- **Recovery bundle management.** Who places the recovery bundle in
  `/data/recovery/` (factory provisioning, or every update), and whether it
  should track the latest installed version or stay at a known-good one.
- **32-bit ARM and RISC-V targets.** Cross-compiling removes the need for a Zig
  compiler on those architectures, but Zig tests them less than x86_64 and
  aarch64. Boot the cross-built binary under QEMU system emulation for each new
  target architecture before relying on it.
- **Bundle distribution path.** Out of scope here; cross-reference the
  feed-server-and-deploy spec when distribution is added.
- **`.swu` compatibility.** If a project needs hawkBit or existing swupdate
  tooling, decide between teaching yoe-init to read `.swu` bundles and handing
  off to a swupdate binary for that case.
- **Where signing keys live.** Specifically: project key in the project repo
  (under git, not committed plaintext), public keys baked into the initramfs at
  build time. Mechanism for the private side TBD in the signing spec. yoe-init
  accepts several trusted keys, which gives rotation a mechanism: ship the next
  key in an update signed by the current one, then switch. The signing spec must
  define that policy and how a compromised key is retired.

---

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
