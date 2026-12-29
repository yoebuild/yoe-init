# Updates

Part of the [yoe-init specification](spec.md).

## Update bundle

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

## Installing an update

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
the [Non-Goals](spec.md#non-goals) set.

Comparing installed content by hash means yoe-init needs no record of what is on
the boot partition; a freshly partitioned disk simply has nothing that matches.

**Progress.** yoe-init weights each image by its installed size and reports
progress, the current image, and the result on the splash and console.

## Network updates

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
