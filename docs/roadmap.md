# Roadmap

Part of the [yoe-init specification](spec.md).

## Phasing

Phases 1 to 5 are complete: they are built and run under QEMU x86_64 with Alpine
images. Phase 6 is in progress: a Raspberry Pi 5 boots through yoe-init, updates
on it are not yet tested, and the documents named under
[Documentation](yoe-integration.md#documentation) are still to be written. Where
the implementation differs from the plan below: yoe computes the layout hash,
and builds the initramfs as an ordinary unit and not as an image type.

Not yet exercised: the `/dev/fb0` fallback, `raw` targets on eMMC boot
partitions, and any display other than QEMU's.

### Phase 1 — initramfs assembly and embed

**Status:** Complete (QEMU x86_64).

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

**Status:** Complete (QEMU x86_64).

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

**Status:** Complete (QEMU x86_64).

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

**Status:** Complete (QEMU x86_64).

- DRM/KMS splash with the built-in font, progress bar, and screens; `/dev/fb0`
  fallback; VT graphics mode and handoff.
- Platform hooks at the four stages.

**Exit criterion:** QEMU with `-device virtio-gpu` shows the logo at boot and
progress during an update, the splash releases the display before `switch_root`,
and a test hook runs at each stage.

### Phase 5 — signing

**Status:** Complete (QEMU x86_64).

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

**Status:** In progress.

- Bring up one real board (likely a Raspberry Pi from `module-rpi`).
- Move the documentation out of `(planned)`.

**Exit criterion:** the real board boots the embedded-initramfs kernel from its
standard bootloader and applies a bundle from USB end-to-end, coming up on the
new rootfs.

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
