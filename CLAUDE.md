# CLAUDE.md

Guidance for working in this repository. yoe-init is the init, updater, and
provisioning tool for [yoe](https://github.com/yoebuild/yoe) images: one static
Zig binary that runs as PID 1 in an initramfs. The design is in `docs/`; start
with [docs/spec.md](docs/spec.md) and [docs/boot.md](docs/boot.md).

## Commands

Use Zig 0.17, the version pinned by `ZIG_VERSION` in both workflows. Source
`envsetup.sh` for the helpers:

```sh
. envsetup.sh
yoe_init_test                # zig fmt --check and unit tests
yoe_init_build [arch]        # x86_64 (default), aarch64, or riscv64
yoe_init_format              # format Zig and Markdown
yoe_init_format_check        # check Markdown formatting, as CI does
yoe_init_release_notes 0.2.0 # preview the GitHub release notes
```

Unit tests cover parsing, partition tables, versions, and drawing. The boot flow
needs a real boot: test it with the `qemu-x86_64-yoe-init` machine in the yoe
repository.

## Rules

- **PID 1 must not exit.** The kernel panics if it does. Errors and panics in
  the boot flow end in `init.rescue()` with a reason a person can act on.
- **Never boot a partly written system.** Record the install as in progress
  before the first write, and clear the record only after the installed version
  is saved. Keep the write order in
  [Installing an update](docs/updates.md#installing-an-update).
- **Check everything before writing anything.** Verify the signature, machine,
  layout, version, hashes, and targets first, so a rejected bundle leaves the
  unit unchanged.
- **Depend only on the kernel ABI.** No libc calls and no third-party packages.
  Syscalls go through `src/sys.zig`; hashing, signatures, and zstd come from
  Zig's standard library.
- **The splash never affects boot.** A display failure turns it off and boot
  continues on the console.
- **Service the watchdog in every wait loop and long write**, so a long update
  is not reset.
- **Send status messages through `src/log.zig`.**
- **Import new files in the `test` block of `src/main.zig`**, or their tests do
  not run.
- **Keep it distro-agnostic.** The rootfs is an opaque image (Alpine, Debian,
  Ubuntu).

## Shared interfaces with yoe

yoe generates `/etc/yoe-init.json` and the `.yupd` bundles. A change to either
format needs a matching change in yoe and an update to
[docs/configuration.md](docs/configuration.md) or
[docs/updates.md](docs/updates.md). Units in the field must be able to install
the next bundle, so call out any incompatibility in the changelog.

## Documentation

Update the matching file in `docs/` in the same change as the behavior it
describes, and [docs/roadmap.md](docs/roadmap.md) when status changes. Diagrams
are hand-written SVG.

## Changelog

Add an entry under `## [Unreleased]` in `CHANGELOG.md` for each change users
will notice.

- Start with a **bold summary** of the benefit, then at most a sentence or two.
- Write for people who use yoe-init. Leave out file names, functions, and
  mechanism; those belong in the commit message.
- Use a flat list, with no `### Added` subheadings or blank lines between
  entries.
- Leave released sections as they are.
- Link to docs with paths relative to the repository root. The release script
  points them at the tagged version on GitHub.

## Releasing

1. Move the `[Unreleased]` entries under a `## [X.Y.Z] - YYYY-MM-DD` heading,
   leaving `## [Unreleased]` empty, and merge that to `main`.
2. Run `yoe_init_tag_release`. It tags `main` with the version at the top of the
   changelog and pushes the tag.

The tag starts `.github/workflows/release.yaml`, which tests, builds the
binaries, and publishes a GitHub release with that changelog section as its
notes. A tag without a changelog section fails before anything is published.

Only the maintainer runs `yoe_init_tag_release`; do not run it or push tags
unless asked. To use the new version in images, update the `yoe-init` unit in
the yoe repository.
