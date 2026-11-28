#!/usr/bin/env bash
# Packages the fork as "Token Bar.app".
#
# Builds with the upstream packaging script, then rebrands the result so it can live beside an
# official CodexBar install: its own bundle identifier, its own app-group prefix, no widget
# extension, and a stable local signature so Keychain and Accessibility grants survive rebuilds.
#
#   Scripts/package_tokenbar.sh [debug|release]
#
# Environment:
#   TOKENBAR_IDENTITY       code-signing identity (default: "Token Bar Dev"; "-" for ad-hoc)
#   TOKENBAR_BUNDLE_ID      bundle identifier (default: dev.tokenbar.TokenBar)
#   TOKENBAR_GROUP_PREFIX   app-group prefix used in place of a team ID (default: TOKENBAR01)
#   TOKENBAR_VERSION        marketing version shown in the app (default: 1.0)
#   TOKENBAR_BUILD          build number (default: 1)
#   TOKENBAR_SKIP_BUILD=1   rebrand the existing CodexBar.app without rebuilding
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONF="${1:-release}"
IDENTITY="${TOKENBAR_IDENTITY:-Token Bar Dev}"
BUNDLE_ID="${TOKENBAR_BUNDLE_ID:-dev.tokenbar.TokenBar}"
GROUP_PREFIX="${TOKENBAR_GROUP_PREFIX:-TOKENBAR01}"
VERSION="${TOKENBAR_VERSION:-1.0}"
BUILD="${TOKENBAR_BUILD:-1}"
SOURCE_APP="$ROOT/CodexBar.app"
APP="$ROOT/Token Bar.app"
PLIST_BUDDY=/usr/libexec/PlistBuddy

if [[ "$IDENTITY" != "-" ]] && ! security find-identity -p codesigning | grep -Fq "\"$IDENTITY\""; then
  echo "ERROR: Code-signing identity not found: $IDENTITY" >&2
  echo "Create it, or set TOKENBAR_IDENTITY=- to sign ad-hoc (Keychain grants then reset on every build)." >&2
  exit 1
fi

if [[ "${TOKENBAR_SKIP_BUILD:-0}" != "1" ]]; then
  CODEXBAR_SIGNING=adhoc APP_TEAM_ID="$GROUP_PREFIX" "$ROOT/Scripts/package_app.sh" "$CONF"
fi
if [[ ! -d "$SOURCE_APP" ]]; then
  echo "ERROR: Missing $SOURCE_APP; run without TOKENBAR_SKIP_BUILD=1 first." >&2
  exit 1
fi

rm -rf "$APP"
ditto "$SOURCE_APP" "$APP"

INFO="$APP/Contents/Info.plist"
set_plist() {
  "$PLIST_BUDDY" -c "Set :$1 $2" "$INFO" 2>/dev/null || "$PLIST_BUDDY" -c "Add :$1 string $2" "$INFO"
}
set_plist CFBundleIdentifier "$BUNDLE_ID"
set_plist CFBundleName "Token Bar"
set_plist CFBundleDisplayName "Token Bar"
# Token Bar versions on its own; upstream's version stays in version.env for merges.
set_plist CFBundleShortVersionString "$VERSION"
set_plist CFBundleVersion "$BUILD"
set_plist NSHumanReadableCopyright "Token Bar is a fork of CodexBar. © 2026 Peter Steinberger. MIT License."
# The app derives its app-group container from this, keeping it apart from CodexBar's.
set_plist CodexBarTeamID "$GROUP_PREFIX"
# Shared Claude sign-in preferences are read from this domain; it must be the one Settings writes to.
set_plist CodexBarDefaultsDomain "$BUNDLE_ID"
# The calendar widget asks for calendar access; macOS requires a reason to show in its prompt.
set_plist NSCalendarsFullAccessUsageDescription "Token Bar shows your next calendar event beside the Dock."
# The fork never updates from upstream's feed.
"$PLIST_BUDDY" -c "Delete :SUFeedURL" "$INFO" 2>/dev/null || true
"$PLIST_BUDDY" -c "Set :SUEnableAutomaticChecks false" "$INFO" 2>/dev/null || true
"$PLIST_BUDDY" -c "Set :SUAutomaticallyUpdate false" "$INFO" 2>/dev/null || true

# The widget extension is tied to upstream's bundle identifier and team; the Dock panels replace it.
rm -rf "$APP/Contents/PlugIns"

# Rename the app in its user-facing text. Only the translated values change; lookup keys, and
# technical names such as CodexBarCLI, CODEXBAR_* variables, and repository URLs, stay as they are.
python3 - "$APP" <<'PY'
import pathlib
import plistlib
import re
import subprocess
import sys

app = pathlib.Path(sys.argv[1])
# "CodexBar" as a word: not part of an identifier, a path, a URL, or "CodexBar.app".
name = re.compile(r"(?<![\w/.\\-])CodexBar(?![\w/]|\.app|-)")


def rename(value):
    if isinstance(value, str):
        return name.sub("Token Bar", value)
    if isinstance(value, dict):
        return {key: rename(item) for key, item in value.items()}
    if isinstance(value, list):
        return [rename(item) for item in value]
    return value


changed = 0
for path in sorted(app.rglob("*.lproj/Localizable.strings*")):
    if "KeyboardShortcuts" in str(path):
        continue
    # plutil reads both the text and the binary form of a strings file.
    converted = subprocess.run(
        ["plutil", "-convert", "xml1", "-o", "-", str(path)], capture_output=True, check=True)
    table = plistlib.loads(converted.stdout)
    renamed = rename(table)
    if renamed != table:
        with path.open("wb") as handle:
            plistlib.dump(renamed, handle, fmt=plistlib.FMT_BINARY)
        changed += 1
print(f"Renamed the app in {changed} localization files")
PY

ENTITLEMENTS="$ROOT/.build/entitlements/TokenBar.entitlements"
mkdir -p "$(dirname "$ENTITLEMENTS")"
cat > "$ENTITLEMENTS" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.application-groups</key>
    <array>
        <string>${GROUP_PREFIX}.com.steipete.codexbar</string>
    </array>
</dict>
</plist>
PLIST

chmod -R u+w "$APP"
xattr -cr "$APP"
find "$APP" -name '._*' -delete

sign() { codesign --force --sign "$IDENTITY" "$@"; }

# Sign from the inside out: Sparkle's nested code, the helpers, then the app itself.
source "$ROOT/Scripts/sparkle_signing_paths.sh"
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
if [[ -d "$SPARKLE" ]]; then
  while IFS= read -r target; do
    sign "$target"
  done <<<"$(codexbar_sparkle_signing_targets "$SPARKLE")"
fi
for helper in CodexBarCLI CodexBar_CodexBarCore.bundle CodexBarClaudeWatchdog; do
  if [[ -e "$APP/Contents/Helpers/$helper" ]]; then
    sign "$APP/Contents/Helpers/$helper"
  fi
done
sign --entitlements "$ENTITLEMENTS" "$APP"

codesign --verify --deep --strict "$APP"
echo "Created $APP"
codesign -dvv "$APP" 2>&1 | grep -E "^(Identifier|Authority)=" || true
