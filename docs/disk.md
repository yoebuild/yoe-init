# Disk initialization

Part of the [yoe-init specification](spec.md).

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
