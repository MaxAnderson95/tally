#!/bin/bash
# Packs a built Tally.app into a drag-to-install disk image: the app and an Applications link, nothing else.
# It neither signs nor notarizes the image; the release does both.
#
# Usage: build-dmg.sh <path to Tally.app> <output .dmg>
set -euo pipefail

if (( $# != 2 )); then
  echo "usage: $0 <app> <output.dmg>" >&2
  exit 2
fi
app="$1"
out="$2"
[[ -d "$app" ]] || { echo "build-dmg.sh: $app is not an app bundle" >&2; exit 2; }

staging="$(mktemp -d "${TMPDIR:-/tmp}/tally-dmg.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
# ditto keeps the framework symlinks and the signatures intact.
ditto "$app" "$staging/Tally.app"
ln -s /Applications "$staging/Applications"
hdiutil create -volname Tally -srcfolder "$staging" -fs APFS -format ULFO -ov "$out"
printf '%s\n' "$out"
