#!/usr/bin/env bash
# this file should be sourced (.), not run as a script

YOE_INIT_BASE=$(readlink -f "$(dirname "${BASH_SOURCE[0]:-$0}")")

# Build for one architecture: x86_64 (default), aarch64, or riscv64.
yoe_init_build() {
	local arch version
	arch=${1:-x86_64}
	version=$(cd "${YOE_INIT_BASE}" && git describe --tags --always --dirty 2>/dev/null || echo "dev")
	(cd "${YOE_INIT_BASE}" && zig build "-Dtarget=${arch}-linux-musl" \
		--release=safe "-Dversion=${version#v}") || return 1
}

yoe_init_test() {
	(cd "${YOE_INIT_BASE}" && zig fmt --check build.zig src && zig build test) || return 1
}

yoe_init_format() {
	(cd "${YOE_INIT_BASE}" && zig fmt build.zig src && prettier --write "**/*.md") || return 1
}

yoe_init_format_check() {
	(cd "${YOE_INIT_BASE}" && prettier --check "**/*.md") || return 1
}

# --- Release -------------------------------------------------------------------
#
# Releasing is two steps:
#
#   1. move the CHANGELOG.md "[Unreleased]" entries under a
#      "## [X.Y.Z] - <date>" heading and merge that to main
#   2. yoe_init_tag_release
#
# Pushing the tag starts .github/workflows/release.yaml, which builds the
# binaries and publishes the GitHub release with that changelog section as its
# notes.

# Preview the release notes for a version.
yoe_init_release_notes() {
	"${YOE_INIT_BASE}/scripts/release-notes.sh" "$1"
}

# Read the version to release out of CHANGELOG.md: the first numbered section.
# Entries still under [Unreleased] need a version heading first.
_yoe_init_release_version() {
	local changelog pending version
	changelog="${YOE_INIT_BASE}/CHANGELOG.md"

	if ! grep -q '^## \[Unreleased\]' "${changelog}"; then
		echo "no [Unreleased] section in CHANGELOG.md" >&2
		return 1
	fi

	pending=$(awk '/^## \[/ { if (found) exit; found = /^## \[Unreleased\]/; next } found' \
		"${changelog}" | tr -d '[:space:]')
	if [ -n "${pending}" ]; then
		echo "CHANGELOG.md has entries under [Unreleased]; give them a version heading first" >&2
		return 1
	fi

	version=$(grep -m1 -oE '^## \[[0-9]+\.[0-9]+\.[0-9]+\]' "${changelog}" | tr -d '#[] ')
	if [ -z "${version}" ]; then
		echo "no released version section in CHANGELOG.md" >&2
		return 1
	fi

	printf '%s\n' "${version}"
}

# Everything yoe_init_tag_release does while on main. Split out so the caller
# restores the original branch whether or not it succeeds.
_yoe_init_tag_on_main() {
	local version tag

	git merge --ff-only origin/main || return 1
	if [ "$(git rev-parse HEAD)" != "$(git rev-parse origin/main)" ]; then
		echo "main has commits that are not on origin; push them first" >&2
		return 1
	fi

	version=$(_yoe_init_release_version) || return 1
	tag="v${version}"
	yoe_init_release_notes "${version}" >/dev/null || return 1

	if git rev-parse -q --verify "refs/tags/${tag}" >/dev/null; then
		echo "tag ${tag} already exists locally" >&2
		return 1
	fi
	if git ls-remote --exit-code --tags origin "refs/tags/${tag}" >/dev/null 2>&1; then
		echo "tag ${tag} already exists on origin" >&2
		return 1
	fi

	git tag -a "${tag}" -m "yoe-init ${tag}" || return 1
	if ! git push origin "refs/tags/${tag}"; then
		git tag -d "${tag}"
		return 1
	fi

	echo "=== tagged and pushed ${tag} ==="
}

# Tag the version named at the top of CHANGELOG.md on main and push the tag,
# then return to the branch that was checked out.
yoe_init_tag_release() {
	(
		cd "${YOE_INIT_BASE}" || exit 1

		if ! git diff --quiet || ! git diff --cached --quiet; then
			echo "yoe_init_tag_release: uncommitted changes; commit or stash them first" >&2
			exit 1
		fi

		branch=$(git symbolic-ref --quiet --short HEAD)
		if [ -z "${branch}" ]; then
			echo "yoe_init_tag_release: HEAD is detached; check out a branch first" >&2
			exit 1
		fi

		git fetch origin || exit 1
		git checkout main || exit 1
		_yoe_init_tag_on_main
		rc=$?
		git checkout "${branch}" || exit 1
		exit ${rc}
	)
}
