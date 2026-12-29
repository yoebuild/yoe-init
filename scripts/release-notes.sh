#!/bin/bash
# Print the GitHub release notes for a version: its CHANGELOG.md section,
# formatted for the release page.
#
# GitHub renders every newline in a release body as a line break, so wrapped
# lines are joined into paragraphs. Links relative to the repository root do
# not resolve on the release page, so they are pointed at the tagged files.
#
# Usage: release-notes.sh <version>   (with or without a leading v)

set -euo pipefail

if [ $# -ne 1 ] || [ -z "$1" ]; then
	echo "Usage: $0 <version>" >&2
	exit 1
fi

VERSION=${1#v}
REPO_URL="https://github.com/yoebuild/yoe-init"
CHANGELOG="$(dirname "${BASH_SOURCE[0]}")/../CHANGELOG.md"

# The version is compared as a plain string, so its dots match only dots.
SECTION=$(awk -v heading="## [${VERSION}]" '
	/^## \[/ { if (found) exit; found = (index($0, heading) == 1); next }
	found { print }
' "$CHANGELOG")

if [ -z "$(printf '%s' "$SECTION" | tr -d '[:space:]')" ]; then
	echo "no entries for version ${VERSION} in CHANGELOG.md" >&2
	exit 1
fi

# Headings, list items, table rows, and block quotes each start a new line;
# anything that follows is a continuation. Fenced code is left alone.
printf '%s\n' "$SECTION" | awk '
	function flush() { if (buf != "") print buf; buf = "" }
	/^[ \t]*(```|~~~)/ { flush(); fence = !fence; print; next }
	fence { print; next }
	/^[ \t]*$/ { flush(); if (started) print ""; next }
	{ started = 1 }
	/^[ \t]*\|/ { flush(); print; next }
	/^(#+ |[ \t]*([-*+]|[0-9]+\.) |> )/ { flush(); buf = $0; next }
	{ sub(/^[ \t]+/, ""); buf = (buf == "" ? $0 : buf " " $0) }
	END { flush() }
' | sed -E "s%\]\(([^):#][^):]*)\)%](${REPO_URL}/blob/v${VERSION}/\1)%g"
