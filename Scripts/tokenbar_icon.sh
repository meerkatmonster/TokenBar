#!/usr/bin/env bash
# Regenerates Best Dock Energy's app icon ("The Regular") and its derived images from the SVG source:
#
#   Resources/TokenBar/AppIcon/TokenBar.svg        the source (edit this one)
#   Resources/TokenBar/AppIcon/TokenBar-1024.png   1024 px render
#   Resources/TokenBar/AppIcon/TokenBar.icns       every iconset size, 16 to 512 at @1x and @2x
#   docs/token-bar-icon.png                        256 px, for the README and docs
#   docs/social-preview.png                        1280×640 banner for the GitHub repository's social preview
#
# Scripts/package_tokenbar.sh copies TokenBar.icns over both of upstream's icons in the packaged app.
# Needs the Swift toolchain and iconutil (Xcode or Command Line Tools); AppKit draws the SVG.
#
#   Scripts/tokenbar_icon.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
ICON_DIR="$ROOT/Resources/TokenBar/AppIcon"
SVG="$ICON_DIR/TokenBar.svg"
[[ -f "$SVG" ]] || { printf 'ERROR: Missing %s\n' "$SVG" >&2; exit 1; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/tokenbar-icon.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
xcrun swiftc -O -o "$WORK/render" "$ROOT/Scripts/tokenbar_icon.swift"

ICONSET="$WORK/TokenBar.iconset"
mkdir "$ICONSET"
for size in 16 32 128 256 512; do
  "$WORK/render" png "$SVG" "$ICONSET/icon_${size}x${size}.png" "$size"
  "$WORK/render" png "$SVG" "$ICONSET/icon_${size}x${size}@2x.png" "$((size * 2))"
done
iconutil --convert icns --output "$WORK/TokenBar.icns" "$ICONSET"

cp "$ICONSET/icon_512x512@2x.png" "$ICON_DIR/TokenBar-1024.png"
cp "$WORK/TokenBar.icns" "$ICON_DIR/TokenBar.icns"
"$WORK/render" png "$SVG" "$ROOT/docs/token-bar-icon.png" 256
"$WORK/render" banner "$SVG" "$ROOT/docs/social-preview.png"
printf 'Regenerated %s, %s, docs/token-bar-icon.png and docs/social-preview.png\n' \
  "${ICON_DIR#"$ROOT"/}/TokenBar-1024.png" "${ICON_DIR#"$ROOT"/}/TokenBar.icns"
