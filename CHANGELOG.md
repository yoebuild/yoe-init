# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.3.0] - 2026-12-29

- **The splash can stay up long enough to be seen.** Set `splash.min_s` to keep
  it on screen while a monitor starts up. Units without a display boot without
  waiting. See [Splash screen](docs/splash.md).

## [0.2.1] - 2026-12-29

- **Faster updates.** Release binaries are now built for speed with safety
  checks on, so compressed images unpack faster. The binary is larger as a
  result.
- **Release notes come from this changelog.** Each GitHub release now lists what
  changed in that version.

## [0.2.0] - 2026-12-29

- **Blank units provision themselves.** A unit with a blank disk partitions it
  and installs from a verified bundle on removable media.
- **Signed updates.** Add an Ed25519 public key to a unit and it installs only
  bundles signed with that key. Units without a key still accept unsigned
  bundles. See [Updates](docs/updates.md).
- **GPT disks.** GPT partition tables are supported alongside MBR, including
  repair of a damaged primary table.
- **Splash screen.** Units with a display show a logo, update progress, and the
  reason when they enter rescue. See [Splash screen](docs/splash.md).
- **Machine hooks.** Run your own scripts at four boot stages. A failed
  `pre-update` hook declines the update. See
  [Platform hooks](docs/boot.md#platform-hooks).
- **Watchdog support.** A configured watchdog stays serviced through boot and
  long updates, and resets a unit that stalls.
- **Rescue on request.** A file named `yoe-init-rescue` on removable media opens
  the rescue shell.
- **Bootloader updates.** Bundles can write raw bootloader images to the disk or
  to eMMC boot areas.
- **Safer rejection of unsuitable bundles.** Every target is checked before
  anything is written, so a bundle that cannot be installed leaves the unit
  unchanged.

## [0.1.0] - 2026-12-29

- **First release.** yoe-init boots Alpine images built by yoe from an initramfs
  inside the kernel, on MBR disks.
- **Whole-image updates.** Bundles (`.yupd`) install from a USB drive, an SD
  card, or `/data/update/`, with every image checked by SHA-256.
- **Interrupted updates recover.** An interrupted install is completed on the
  next boot, and a partly written system never boots.
- **Data partition created on first boot.** Missing trailing partitions are
  created and formatted.
- **Rescue shell.** A unit that cannot boot shows the reason and opens a shell.
- **Check a bundle from a running system** with `yoe-init verify <bundle>`.
