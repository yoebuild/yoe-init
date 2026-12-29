# Alternatives considered

Part of the [yoe-init specification](spec.md).

## swupdate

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
format or hand off to swupdate for that case; see
[Open Questions](roadmap.md#open-questions).

## RAUC

[RAUC](https://rauc.io/) is built around A/B slot switching, runs in the full
rootfs, and reports progress over D-Bus. It fits neither the single-image design
nor an initramfs.

## bootc (boot and upgrade via container images)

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

## Why Zig (and not Go, C, or Rust)

yoe-init could plausibly be written in Go — the language yoe already maintains,
with u-root and gokrazy as precedent for Go as PID 1 in an initramfs — or in C
against the static musl toolchain every build container already ships, or in
Rust. Each was weighed:

- **Go.** A static Go binary starts at ~1.5–2 MiB before yoe-init does anything,
  against a budget where every megabyte rides inside every kernel image; and the
  runtime (GC, signal handling, scheduler) is more machinery than a PID-1
  decision tree needs in a crash-must-not-happen context.
- **C.** No new toolchain units, but no errors-as-values — the decision tree's
  main failure mode is exactly the lost-error-context problem the
  [Problem Frame](spec.md#problem-frame) calls out in shell, and C shares it
  absent disciplined conventions. C would also need external libraries for
  Ed25519 and zstd.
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
  pre-1.0 version pin (see [Open Questions](roadmap.md#open-questions)). Zig
  cross-compiles to every target from one compiler, so the build runs on the
  host architecture and needs no compiler under QEMU.
