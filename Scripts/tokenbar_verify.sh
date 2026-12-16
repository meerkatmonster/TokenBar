#!/usr/bin/env bash
# Builds (when needed) and runs the Best Dock Energy panel verification tool.
#
#   Scripts/tokenbar_verify.sh dock
#   Scripts/tokenbar_verify.sh wait-visible 300            # both panels; add usage or widgets for one
#   Scripts/tokenbar_verify.sh capture /tmp/dock.png
#   Scripts/tokenbar_verify.sh click usage /tmp/usage-menu.png --timeout 6
#   Scripts/tokenbar_verify.sh context-menu usage "Dock Settings"
#
# Do not invoke "Refresh Now" this way: a manual refresh is what may raise the Claude Keychain prompt.
#
# See Scripts/tokenbar_verify.swift for every command and its exit codes. `click` and `context-menu`
# send real clicks: the pointer jumps to the panel briefly, and the terminal running this needs
# Accessibility access (System Settings > Privacy & Security > Accessibility). `capture` and screenshots
# need Screen Recording access. Set TOKENBAR_BUNDLE_ID for a build packaged with another identifier.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE="$ROOT/Scripts/tokenbar_verify.swift"
BINARY="$ROOT/.build/tokenbar-verify/tokenbar-verify"

if [[ ! -x "$BINARY" || "$SOURCE" -nt "$BINARY" ]]; then
  mkdir -p "$(dirname "$BINARY")"
  swiftc -O "$SOURCE" -o "$BINARY"
fi

exec "$BINARY" "$@"
