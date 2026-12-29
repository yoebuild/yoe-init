# yoe-init

[![CI](https://github.com/yoebuild/yoe-init/actions/workflows/ci.yaml/badge.svg)](https://github.com/yoebuild/yoe-init/actions/workflows/ci.yaml)

**Boot, update, and provision embedded Linux devices with one small binary.**

yoe-init runs first on every boot. It checks the disk, installs an update when
it finds a newer one, and starts your system. It is the init, updater, and
provisioning tool for [yoe](https://github.com/yoebuild/yoe) images: a static
Zig binary of about 746 KB (x86_64).

![A bundle from USB, SD, or the network is checked and installed by yoe-init](docs/overview.svg)

## Why yoe-init

- **Simple updates.** Copy one `.yupd` file to a USB drive or SD card, or have
  your application download it to the data partition. The next boot installs it.
- **Safe to interrupt.** An interrupted update is completed or recovered on the
  next boot. A partly written system never boots.
- **Devices that provision themselves.** A blank unit partitions its disk and
  installs from removable media.
- **Signing when you need it.** Every bundle is checked with SHA-256. Add an
  Ed25519 key and units accept only bundles signed with it.
- **Clear status.** Progress appears on the console and on a splash screen when
  the unit has a display.
- **Room for your hardware.** Run your own scripts at defined boot stages.
- **A way back in.** When a unit can neither boot nor update, it shows the
  reason and opens a rescue shell.

Updates replace a single system image (no A/B slots), a design carried forward
from the
[yoe-distro updater](https://github.com/YoeDistro/yoe-distro/blob/master/docs/updater.md).

## How it works

yoe-init lives in an initramfs built into the kernel image, so the bootloader
has one file to load and the two always match.

![The bootloader loads one kernel image containing yoe-init, which starts the rootfs](docs/kernel-image.svg)

On each boot, yoe-init chooses one of three paths:

| Path       | When                                                  | What happens                               |
| ---------- | ----------------------------------------------------- | ------------------------------------------ |
| **Boot**   | The system is healthy and there is nothing newer      | Mounts the rootfs and starts it            |
| **Update** | A newer bundle is found, or the system needs repair   | Installs the bundle, then boots or reboots |
| **Rescue** | Nothing can be booted or installed, or you ask for it | Shows the reason and opens a shell         |

See the [full boot flow](docs/boot.md) for each decision along the way.

## Status

yoe-init is at an early stage and works with Alpine images built by yoe.

| Feature                                                           | QEMU x86_64 | Raspberry Pi 5 |
| ----------------------------------------------------------------- | ----------- | -------------- |
| Boot                                                              | Yes         | Yes            |
| Signed bundles, provisioning, GPT, hooks, splash screen, watchdog | Yes         | Not yet tested |

## Getting started

To use yoe-init in an image, see
[Image Updates with yoe-init](https://github.com/yoebuild/yoe/blob/main/docs/updates.md)
in the yoe docs. yoe builds the initramfs, the kernel, and an update bundle for
you.

To build yoe-init itself, use Zig 0.17:

```sh
zig build test
zig build -Dtarget=x86_64-linux-musl --release=safe
```

## Documentation

- [Boot](docs/boot.md): boot flow, responsibilities, and hooks
- [Updates](docs/updates.md): bundle format, signing, and installation
- [Disk initialization](docs/disk.md): layout check and provisioning
- [Configuration](docs/configuration.md): `/etc/yoe-init.json` reference
- [Specification](docs/spec.md): goals, design, and the full document index
- [Roadmap](docs/roadmap.md): phases and open questions
- [Changelog](CHANGELOG.md): what changed in each release
