# Configuration

Part of the [yoe-init specification](spec.md).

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
    "display_wait_s": 2,
    "min_s": 0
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
  [Update bundle](updates.md#update-bundle).
- `disk.data_on_failure` is `format` or `rescue`; see
  [Disk initialization](disk.md).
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
- `splash.min_s` is the shortest time the splash stays up on a boot. The default
  is 0. See [Splash screen](splash.md).
