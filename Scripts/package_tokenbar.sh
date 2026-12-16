#!/usr/bin/env bash
# Packages the fork as "Best Dock Energy.app" (called Token Bar during development).
#
# Builds with the upstream packaging script, then rebrands the result so it can live beside an
# official CodexBar install: its own bundle identifier, its own app-group prefix, no widget
# extension, no test or widget resources, no update feed, and a stable local signature so Keychain
# and Accessibility grants survive rebuilds. It also marks the bundle with `TokenBarFeatures`, which
# is what turns the Dock panels on: other builds of this source behave like CodexBar.
# Everything happens in a stage under .build; the previous output is replaced only after the
# staged bundle passes signature, Info.plist, and entitlement checks.
# With TOKENBAR_NOTARIZE=1 it also notarizes and staples, and writes the download to share to dist/ (see "Share a
# build" in docs/token-bar.md).
# It also embeds TokenBarPauseHelper in Contents/Helpers, signed with the same identity: the crash helper that
# resumes paused Orca agents if Best Dock Energy dies while they are frozen, and puts Best Dock Energy's own icon
# (Resources/TokenBar/AppIcon/TokenBar.icns) in place of both of upstream's icons.
#
# An identity with a Team ID (Apple Development or Developer ID Application) signs with the Hardened Runtime,
# a secure timestamp and the entitlements in docs/token-bar.md, nested code first. A teamless identity (the
# self-signed "Token Bar Dev", or ad-hoc) signs without the Hardened Runtime, as before.
#
#   Scripts/package_tokenbar.sh [debug|release]      (default: release)
#
# Environment:
#   TOKENBAR_IDENTITY        exact name or SHA-1 fingerprint (default: "Token Bar Dev"; "-" for ad-hoc)
#   TOKENBAR_TEAM_ID         the identity's Team ID; read from its certificate when unset, and must agree with it
#   TOKENBAR_TIMESTAMP       1 (default) requests a secure timestamp (network) when a Team ID signs; 0 skips it
#   TOKENBAR_NOTARIZE        1 notarizes and staples before publishing, and writes dist/BestDockEnergy-<version>.zip;
#                            0 (default). Developer ID only; see below
#   TOKENBAR_NOTARY_PROFILE  notarytool keychain profile for TOKENBAR_NOTARIZE=1 (from `notarytool store-credentials`)
#   TOKENBAR_DMG             1 also writes dist/BestDockEnergy-<version>.dmg, signed, notarized and stapled; 0 (default).
#                            Needs TOKENBAR_NOTARIZE=1
#   TOKENBAR_BUNDLE_ID       bundle identifier (default: io.github.meerkatmonster.BestDockEnergy); not under com.steipete,
#                            and one containing ".debug" gets the debug app group, as AppGroupSupport does
#   TOKENBAR_GROUP_PREFIX    app-group fallback prefix for teamless signatures (default: TOKENBAR01)
#   TOKENBAR_VERSION         marketing version shown in the app (default: DEFAULT_VERSION below)
#   TOKENBAR_BUILD           build number (default: the number of commits at HEAD, so it grows with every release)
#   TOKENBAR_SKIP_BUILD      1 reuses an existing CodexBar.app; 0 (default) builds one
#   TOKENBAR_INPUT_APP       path to the existing bundle when skipping the build
#   TOKENBAR_PAUSE_HELPER    path to a built TokenBarPauseHelper to embed (default: build it with SwiftPM)
set -euo pipefail
export LC_ALL=C

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
(( $# <= 1 )) || die "Expected at most one argument: debug or release."
CONF="${1:-release}"
# The app's name and the marketing version are set here and nowhere else in this script.
APP_NAME="Best Dock Energy"
DEFAULT_VERSION="1.0.0"
FILE_NAME="${APP_NAME// /}"
[[ "$CONF" == debug || "$CONF" == release ]] || die "Invalid configuration '$CONF' (expected debug or release)."
IDENTITY="${TOKENBAR_IDENTITY-Token Bar Dev}"
BUNDLE_ID="${TOKENBAR_BUNDLE_ID-io.github.meerkatmonster.BestDockEnergy}"
GROUP_PREFIX="${TOKENBAR_GROUP_PREFIX-TOKENBAR01}"
VERSION="${TOKENBAR_VERSION-$DEFAULT_VERSION}"
BUILD="${TOKENBAR_BUILD-}"
DMG="${TOKENBAR_DMG:-0}"
DIST="$ROOT/dist"
SKIP_BUILD="${TOKENBAR_SKIP_BUILD:-0}"
SOURCE_APP="${TOKENBAR_INPUT_APP-$ROOT/CodexBar.app}"
OUTPUT="$ROOT/$APP_NAME.app"
NOTICES_SOURCE="$ROOT/Sources/CodexBar/Resources/TokenBar/THIRD_PARTY_NOTICES.txt"
TEAM_ID_OVERRIDE="${TOKENBAR_TEAM_ID-}"
TIMESTAMP="${TOKENBAR_TIMESTAMP:-1}"
NOTARIZE="${TOKENBAR_NOTARIZE:-0}"
NOTARY_PROFILE="${TOKENBAR_NOTARY_PROFILE-}"
ICON_SOURCE="$ROOT/Resources/TokenBar/AppIcon/TokenBar.icns"

# Every component starts with a letter, as bundle identifiers and defaults domains expect.
bundle_pattern='^[A-Za-z][A-Za-z0-9-]*(\.[A-Za-z][A-Za-z0-9-]*)+$'
prefix_pattern='^[A-Z0-9]{10}$'
version_pattern='^[0-9]+(\.[0-9]+){0,2}$'
[[ "$BUNDLE_ID" =~ $bundle_pattern ]] ||
  die "Invalid TOKENBAR_BUNDLE_ID (expected dot-separated components of ASCII letters, digits, or hyphens, each starting with a letter)."
# The upstream namespace belongs to CodexBar: such an identifier would share its defaults and LaunchServices
# identity, and the runtime ignores CodexBarDefaultsDomain declarations there.
bundle_id_lower=$(printf '%s' "$BUNDLE_ID" | tr '[:upper:]' '[:lower:]')
[[ "$bundle_id_lower" != com.steipete && "$bundle_id_lower" != com.steipete.* ]] ||
  die "Invalid TOKENBAR_BUNDLE_ID: com.steipete identifiers belong to CodexBar; choose your own namespace."
[[ "$GROUP_PREFIX" =~ $prefix_pattern ]] || die "Invalid TOKENBAR_GROUP_PREFIX (expected 10 uppercase ASCII letters or digits)."
[[ "$VERSION" =~ $version_pattern ]] || die "Invalid TOKENBAR_VERSION (expected 1 to 3 dot-separated decimal components)."
# The build number must never go backwards (an updater compares it), so it defaults to the commit count. A
# shallow clone, or a source folder that is not its own checkout, would count the wrong history.
commit_count() {
  local top shallow
  top=$(git -C "$ROOT" rev-parse --show-toplevel 2>/dev/null) && [[ "$top" -ef "$ROOT" ]] ||
    die "Cannot number the build: $ROOT is not a git checkout; set TOKENBAR_BUILD."
  shallow=$(git -C "$ROOT" rev-parse --is-shallow-repository) || die "Cannot read the git checkout; set TOKENBAR_BUILD."
  [[ "$shallow" == false ]] ||
    die "Cannot number the build from a shallow clone; run 'git fetch --unshallow' or set TOKENBAR_BUILD."
  git -C "$ROOT" rev-list --count HEAD || die "Cannot count the commits; set TOKENBAR_BUILD."
}
if [[ -z "${TOKENBAR_BUILD+x}" ]]; then
  BUILD=$(commit_count)
fi
[[ "$BUILD" =~ $version_pattern ]] || die "Invalid TOKENBAR_BUILD (expected 1 to 3 dot-separated decimal components)."
[[ "$SKIP_BUILD" == 0 || "$SKIP_BUILD" == 1 ]] || die "Invalid TOKENBAR_SKIP_BUILD (expected 0 or 1)."
[[ -z "$TEAM_ID_OVERRIDE" || "$TEAM_ID_OVERRIDE" =~ $prefix_pattern ]] ||
  die "Invalid TOKENBAR_TEAM_ID (expected 10 uppercase ASCII letters or digits)."
[[ "$TIMESTAMP" == 0 || "$TIMESTAMP" == 1 ]] || die "Invalid TOKENBAR_TIMESTAMP (expected 0 or 1)."
[[ "$NOTARIZE" == 0 || "$NOTARIZE" == 1 ]] || die "Invalid TOKENBAR_NOTARIZE (expected 0 or 1)."
[[ "$DMG" == 0 || "$DMG" == 1 ]] || die "Invalid TOKENBAR_DMG (expected 0 or 1)."
[[ "$DMG" == 0 || "$NOTARIZE" == 1 ]] || die "TOKENBAR_DMG=1 needs TOKENBAR_NOTARIZE=1."
[[ -f "$ICON_SOURCE" && ! -L "$ICON_SOURCE" ]] ||
  die "Missing Best Dock Energy's icon at $ICON_SOURCE (regenerate it with Scripts/tokenbar_icon.sh)."
[[ -f "$ROOT/LICENSE" && ! -L "$ROOT/LICENSE" ]] || die "Missing repository LICENSE."
[[ -f "$NOTICES_SOURCE" && ! -L "$NOTICES_SOURCE" ]] ||
  die "Missing the notices at $NOTICES_SOURCE (regenerate them with Scripts/tokenbar_notices.py)."
[[ "$SKIP_BUILD" == 1 || -z "${TOKENBAR_INPUT_APP+x}" ]] || die "TOKENBAR_INPUT_APP requires TOKENBAR_SKIP_BUILD=1."
if [[ "$SKIP_BUILD" == 1 && $# -eq 1 ]]; then
  printf 'Note: TOKENBAR_SKIP_BUILD=1 reuses the input bundle as built; the %s argument is not used.\n' "$CONF" >&2
fi

resolve_identity() {
  if [[ "$IDENTITY" == "-" ]]; then
    printf '%s\t%s\n' - -
    return
  fi

  local identities line fingerprint name annotation selected="" selected_name="" unusable=""
  local fingerprint_pattern='^[[:xdigit:]]{40}$'
  local identity_pattern='^[[:space:]]*[0-9]+\)[[:space:]]+([[:xdigit:]]{40})[[:space:]]+"([^"]+)"([[:space:]]+\(([^)]*)\))?[[:space:]]*$'
  local requested_hash
  requested_hash=$(printf '%s' "$IDENTITY" | tr '[:lower:]' '[:upper:]')
  # A local self-signed certificate can appear only under Matching identities.
  identities=$(security find-identity -p codesigning) || die "Unable to list code-signing identities."
  while IFS= read -r line; do
    [[ "$line" != *"Valid identities only"* ]] || break
    [[ "$line" =~ $identity_pattern ]] || continue
    fingerprint="${BASH_REMATCH[1]}"
    name="${BASH_REMATCH[2]}"
    annotation="${BASH_REMATCH[4]}"
    if [[ "$IDENTITY" =~ $fingerprint_pattern ]]; then
      [[ "$fingerprint" == "$requested_hash" ]] || continue
    else
      [[ "$name" == "$IDENTITY" ]] || continue
    fi
    # A self-signed certificate is reported as not trusted, which codesign accepts. Anything else (expired,
    # revoked, ...) cannot sign, so say what is wrong with it rather than that it is missing.
    if [[ -n "$annotation" && "$annotation" != CSSMERR_TP_NOT_TRUSTED ]]; then
      unusable="$annotation"
      continue
    fi
    [[ -z "$selected" || "$selected" == "$fingerprint" ]] ||
      die "Ambiguous code-signing identity '$IDENTITY'; use a SHA-1 fingerprint."
    selected="$fingerprint"
    selected_name="$name"
  done <<<"$identities"
  [[ -n "$selected" || -z "$unusable" ]] || die "Code-signing identity '$IDENTITY' cannot sign: $unusable."
  [[ -n "$selected" ]] || die "Code-signing identity not found: '$IDENTITY'."
  printf '%s\t%s\n' "$selected" "$selected_name"
}

# The Team ID of an Apple-issued identity is its certificate's subject OU. (The parenthesised ID in an Apple
# Development name is the person's, not the team's.) Reads only the public certificate: no private-key use,
# so no Keychain prompt.
certificate_team() {
  local name="$1" fingerprint="$2" certificates
  certificates=$(security find-certificate -a -c "$name" -Z -p) ||
    die "Unable to read the certificate of the code-signing identity."
  python3 -c '
import base64
import re
import sys

wanted = sys.argv[1]
current, lines, collecting, der = None, [], False, None
for line in sys.stdin.read().splitlines():
    match = re.match(r"^SHA-1 hash: ([0-9A-Fa-f]{40})$", line.strip())
    if match:
        current = match.group(1).upper()
    elif "-----BEGIN CERTIFICATE-----" in line:
        collecting, lines = True, []
    elif "-----END CERTIFICATE-----" in line:
        collecting = False
        if current == wanted:
            der = base64.b64decode("".join(lines))
            break
    elif collecting:
        lines.append(line.strip())
if der is None:
    sys.exit("ERROR: The code-signing identity'"'"'s certificate was not found.")


def element(data, start):
    tag, length, offset = data[start], data[start + 1], start + 2
    if length & 0x80:
        count = length & 0x7F
        length, offset = int.from_bytes(data[offset:offset + count], "big"), offset + count
    return tag, offset, offset + length


def children(data, start, end):
    while start < end:
        tag, content, stop = element(data, start)
        yield tag, content, stop
        start = stop


_, cert_start, cert_end = element(der, 0)
_, tbs_start, tbs_end = next(children(der, cert_start, cert_end))
fields = [item for item in children(der, tbs_start, tbs_end) if item[0] != 0xA0]
_, subject_start, subject_end = fields[4]  # serial, signature, issuer, validity, subject
units = set()
for _, set_start, set_end in children(der, subject_start, subject_end):
    for _, pair_start, pair_end in children(der, set_start, set_end):
        (_, oid_start, oid_end), (_, value_start, value_end) = list(children(der, pair_start, pair_end))[:2]
        if der[oid_start:oid_end] == bytes([0x55, 0x04, 0x0B]):
            units.add(der[value_start:value_end].decode("utf-8", "replace"))
teams = {unit for unit in units if re.fullmatch(r"[A-Z0-9]{10}", unit)}
if len(teams) > 1:
    sys.exit("ERROR: The code-signing certificate names more than one Team ID.")
print(next(iter(teams), ""))
' "$fingerprint" <<<"$certificates" || die "Unable to read the Team ID from the code-signing certificate."
}

IFS=$'\t' read -r CODESIGN_ID IDENTITY_NAME <<<"$(resolve_identity)"
[[ -n "$CODESIGN_ID" ]] || exit 1

# Only Apple's certificate authorities issue identities with a Team ID; a self-signed certificate never has one
# that codesign would record, whatever its subject says.
APPLE_ISSUED=0
case "$IDENTITY_NAME" in
  "Developer ID Application: "* | "Apple Development: "* | "Apple Distribution: "* | "Mac Developer: "*) APPLE_ISSUED=1 ;;
esac
TEAM=""
if [[ "$APPLE_ISSUED" == 1 ]]; then
  TEAM=$(certificate_team "$IDENTITY_NAME" "$CODESIGN_ID")
  [[ -n "$TEAM" || -n "$TEAM_ID_OVERRIDE" ]] ||
    die "The code-signing certificate names no Team ID; set TOKENBAR_TEAM_ID to the identity's team."
fi
if [[ -n "$TEAM_ID_OVERRIDE" ]]; then
  [[ "$APPLE_ISSUED" == 1 ]] ||
    die "TOKENBAR_TEAM_ID is $TEAM_ID_OVERRIDE, but the identity has no Team ID (ad-hoc or self-signed)."
  [[ -z "$TEAM" || "$TEAM" == "$TEAM_ID_OVERRIDE" ]] ||
    die "TOKENBAR_TEAM_ID is $TEAM_ID_OVERRIDE, but the code-signing certificate's Team ID is $TEAM."
  TEAM="$TEAM_ID_OVERRIDE"
fi

DEVELOPER_ID=0
[[ "$IDENTITY_NAME" != "Developer ID Application: "* ]] || DEVELOPER_ID=1
LOCAL_NOTE="Note: local build; not for public distribution; Gatekeeper on other Macs will block it until it is signed with Developer ID and notarized."
if [[ "$NOTARIZE" == 1 ]]; then
  [[ "$DEVELOPER_ID" == 1 ]] || die "TOKENBAR_NOTARIZE=1 needs a Developer ID Application identity."
  [[ "$TIMESTAMP" == 1 ]] || die "TOKENBAR_NOTARIZE=1 needs a secure timestamp; leave TOKENBAR_TIMESTAMP at 1."
  [[ -n "$NOTARY_PROFILE" ]] || die "TOKENBAR_NOTARIZE=1 needs TOKENBAR_NOTARY_PROFILE (a notarytool keychain profile)."
  [[ ! -L "$DIST" && ( ! -e "$DIST" || -d "$DIST" ) ]] || die "Expected a real directory for the downloads at $DIST."
fi
printf 'Packaging %s %s (build %s).\n' "$APP_NAME" "$VERSION" "$BUILD"
if [[ -n "$TEAM" ]]; then
  if [[ "$TIMESTAMP" == 1 ]]; then
    printf 'Signing for team %s with the Hardened Runtime and a secure timestamp.\n' "$TEAM"
  else
    printf 'Signing for team %s with the Hardened Runtime, without a secure timestamp (TOKENBAR_TIMESTAMP=0).\n' "$TEAM"
  fi
else
  printf 'Signing without a Team ID: no Hardened Runtime.\n'
fi
if [[ "$DEVELOPER_ID" == 0 ]]; then
  printf '%s\n' "$LOCAL_NOTE" >&2
elif [[ "$NOTARIZE" == 0 ]]; then
  printf 'Note: Developer ID signature, not notarized; Gatekeeper on other Macs will block it until it is notarized (TOKENBAR_NOTARIZE=1).\n' >&2
fi
if [[ "$SKIP_BUILD" != "1" ]]; then
  TOKENBAR_PACKAGE=1 CODEXBAR_SIGNING=adhoc APP_TEAM_ID="$GROUP_PREFIX" "$ROOT/Scripts/package_app.sh" "$CONF"
fi

# The pause helper: built for the same architectures as the app (ARCHES, default the host's).
build_pause_helper() {
  local arch bin slice
  local -a arches slices=()
  read -r -a arches <<<"${ARCHES:-$(uname -m)}"
  for arch in "${arches[@]}"; do
    swift build -c "$CONF" --arch "$arch" --product TokenBarPauseHelper >&2 ||
      die "Unable to build TokenBarPauseHelper for $arch."
    bin=$(swift build -c "$CONF" --arch "$arch" --show-bin-path) || die "Unable to locate the $arch build products."
    # Some build systems reuse one products folder for every architecture, so copy each slice aside before the
    # next build overwrites it, and check it really is that architecture.
    slice="$ROOT/.build/tokenbar-pause-helper/$arch/TokenBarPauseHelper"
    mkdir -p "${slice%/*}"
    cp -f "$bin/TokenBarPauseHelper" "$slice" || die "Unable to copy the $arch TokenBarPauseHelper."
    [[ "$(lipo -archs "$slice")" == "$arch" ]] ||
      die "TokenBarPauseHelper built for $arch has architectures '$(lipo -archs "$slice")'."
    slices+=("$slice")
  done
  if (( ${#slices[@]} == 1 )); then
    printf '%s\n' "${slices[0]}"
    return
  fi
  mkdir -p "$ROOT/.build/tokenbar-pause-helper"
  lipo -create -output "$ROOT/.build/tokenbar-pause-helper/TokenBarPauseHelper" "${slices[@]}" ||
    die "Unable to combine the TokenBarPauseHelper slices."
  printf '%s\n' "$ROOT/.build/tokenbar-pause-helper/TokenBarPauseHelper"
}
PAUSE_HELPER="${TOKENBAR_PAUSE_HELPER-}"
if [[ -z "$PAUSE_HELPER" ]]; then
  PAUSE_HELPER=$(cd "$ROOT" && build_pause_helper)
fi
[[ -f "$PAUSE_HELPER" && ! -L "$PAUSE_HELPER" ]] || die "Expected a built TokenBarPauseHelper at '$PAUSE_HELPER'."
while [[ "$SOURCE_APP" == */ && "$SOURCE_APP" != / ]]; do
  SOURCE_APP="${SOURCE_APP%/}"
done
[[ -d "$SOURCE_APP" && ! -L "$SOURCE_APP" ]] || die "Expected a real CodexBar.app directory at '$SOURCE_APP'."
[[ "$SOURCE_APP" == /* ]] || SOURCE_APP="$PWD/$SOURCE_APP"

# Stage on the output's volume (inside the ignored .build) so publication is a rename.
mkdir -p "$ROOT/.build"
STAGE=$(mktemp -d "$ROOT/.build/tokenbar-package.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# Named as it will be installed: the download's archive carries this folder name.
APP="$STAGE/$APP_NAME.app"
ENTITLEMENTS="$STAGE/TokenBar.entitlements"
ditto "$SOURCE_APP" "$APP"

# Check the copied input before altering its signature. An ad-hoc seal detects damage
# and substitutions after signing, but only a trusted source can establish provenance.
codesign --verify --deep --strict "$APP" || die "The input bundle's code seal does not verify."
printf 'Verified the input bundle seal.\n'

# Confirm these paths are real directories and the app identifies itself as CodexBar.
python3 - "$APP" <<'PY'
import plistlib
import sys
from pathlib import Path

app = Path(sys.argv[1])
for relative in (
    "Contents", "Contents/MacOS", "Contents/Helpers", "Contents/Resources",
    "Contents/Frameworks", "Contents/Helpers/CodexBar_CodexBarCore.bundle",
    "Contents/Resources/CodexBar_CodexBarCore.bundle",
    "Contents/Resources/KeyboardShortcuts_KeyboardShortcuts.bundle",
):
    path = app / relative
    if path.is_symlink() or not path.is_dir():
        sys.exit(f"ERROR: Expected a real directory at {path}")
info_path = app / "Contents/Info.plist"
if info_path.is_symlink() or not info_path.is_file():
    sys.exit(f"ERROR: Expected a regular Info.plist at {info_path}")
with info_path.open("rb") as handle:
    info = plistlib.load(handle)
if (not isinstance(info, dict) or info.get("CFBundlePackageType") != "APPL"
        or info.get("CFBundleExecutable") != "CodexBar"
        or info.get("CFBundleIdentifier") not in ("com.steipete.codexbar", "com.steipete.codexbar.debug")):
    sys.exit("ERROR: Expected CodexBar bundle metadata in the input Info.plist.")
PY

require_macho() {
  local binary="$1" expected="$2"
  if [[ -L "$binary" || ! -f "$binary" || ! -x "$binary" ]] ||
    ! otool -arch all -hv "$binary" | awk -v expected="$expected" '
      $1 ~ /^MH_(MAGIC|CIGAM)/ { found = 1; if ($5 != expected) exit 1 }
      END { if (!found) exit 1 }
    '; then
    die "Expected a Mach-O $expected at $binary."
  fi
}

require_macho "$APP/Contents/MacOS/CodexBar" EXECUTE
require_macho "$APP/Contents/Helpers/CodexBarCLI" EXECUTE
require_macho "$APP/Contents/Helpers/CodexBarClaudeWatchdog" EXECUTE
require_macho "$PAUSE_HELPER" EXECUTE

source "$ROOT/Scripts/sparkle_signing_paths.sh"
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
SPARKLE_TARGETS=$(codexbar_sparkle_signing_targets "$SPARKLE")
while IFS= read -r target; do
  case "$target" in
    */Autoupdate|*/Updater|*/Downloader|*/Installer) require_macho "$target" EXECUTE ;;
    */Sparkle) require_macho "$target" DYLIB ;;
  esac
done <<<"$SPARKLE_TARGETS"
printf 'Verified CodexBar, helpers, and Sparkle bundle layout.\n'

chmod -R -P u+w "$APP"
xattr -crs "$APP"
find "$APP" -name '._*' -delete

# The crash helper Best Dock Energy starts in its own session when it pauses agents.
PAUSE_HELPER_APP="$APP/Contents/Helpers/TokenBarPauseHelper"
PAUSE_HELPER_ID="$BUNDLE_ID.pause-helper"
rm -f "$PAUSE_HELPER_APP"
cp "$PAUSE_HELPER" "$PAUSE_HELPER_APP"
chmod 755 "$PAUSE_HELPER_APP"
require_macho "$PAUSE_HELPER_APP" EXECUTE

# The upstream widget and provisioning profile belong to the original bundle identity. The widget's
# resources and the test target's fixtures are copied in by upstream's packaging but never used here.
rm -rf "$APP/Contents/PlugIns"
rm -f "$APP/Contents/embedded.provisionprofile"
rm -rf "$APP/Contents/Resources/CodexBar_CodexBarWidget.bundle"
find "$APP/Contents" -name '*Tests.bundle' -prune -exec rm -rf {} +

# Strip both SwiftPM and loose copies. A reused upstream CLI still embeds the table,
# so reject it rather than producing a partly cleaned package. The only logos that stay are the official files
# listed in TokenBarOfficialLogo.swift, each byte for byte as published (name and SHA-256).
find "$APP/Contents" \
  \( -iname 'ProviderIcon-*.svg' -o -iname 'Brand-ProviderIcon-*' \) -delete
python3 - "$APP/Contents" "$ROOT/Sources/CodexBar/Resources" "$ICON_SOURCE" \
  "$ROOT/Sources/CodexBarCore/TokenBar/TokenBarOfficialLogo.swift" <<'PY'
import base64
import hashlib
import re
import sys
from pathlib import Path

contents, sources, icon, allowlist_source = map(Path, sys.argv[1:])
allowed = {f"{name}.{extension}": digest for name, extension, digest in re.findall(
    r'name: "([^"]+)",\s*fileExtension: "([^"]+)",\s*sha256: "([0-9a-f]{64})"', allowlist_source.read_text())}
if len(allowed) != 2:
    sys.exit(f"ERROR: Expected two official logo files in {allowlist_source}, found {len(allowed)}")
# Anything that looks like a mark: every SVG, and images or documents named after a logo or provider.
looks_like_logo = re.compile(r"(?i)(logo|blossom|providericon|anthropic|claude|openai|codex|^oai_)")
artwork = {".png", ".pdf", ".jpg", ".jpeg", ".gif", ".tif", ".tiff", ".webp", ".heic", ".icns"}
found = set()
cli = (contents / "Helpers/CodexBarCLI").read_bytes()
for path in sources.glob("ProviderIcon-*.svg"):
    if base64.b64encode(path.read_bytes()) in cli:
        sys.exit("ERROR: Embedded provider artwork in CodexBarCLI. Rebuild without TOKENBAR_SKIP_BUILD.")
for path in contents.rglob("*"):
    if path.is_symlink() or not path.is_file():
        continue
    if path.name == "Icon-classic.icns":
        path.unlink()
        path.write_bytes(icon.read_bytes())
    if b"M17.0674 3.26367L17.0674" in path.read_bytes():
        sys.exit(f"ERROR: Chatbox artwork remains in {path}")
    if path.name in allowed:
        if hashlib.sha256(path.read_bytes()).hexdigest() != allowed[path.name]:
            sys.exit(f"ERROR: Altered official logo {path}")
        if "CodexBar_CodexBar.bundle" in path.parts:
            found.add(path.name)
    elif path.suffix.lower() == ".svg" or (
            path.suffix.lower() in artwork and looks_like_logo.search(path.name)):
        sys.exit(f"ERROR: Logo not on the allowlist: {path}")
missing = sorted(set(allowed) - found)
if missing:
    sys.exit(f"ERROR: Official logo missing from CodexBar_CodexBar.bundle: {', '.join(missing)}")
PY

# Best Dock Energy's own icon replaces upstream's, in both files the app uses.
for icon in Icon.icns Icon-classic.icns; do
  rm -f "$APP/Contents/Resources/$icon"
  cp "$ICON_SOURCE" "$APP/Contents/Resources/$icon"
  chmod 644 "$APP/Contents/Resources/$icon"
done

package_plists() {
  python3 - "$1" "$APP" "$BUNDLE_ID" "${TEAM:-$GROUP_PREFIX}" "$VERSION" "$BUILD" "$APP_NAME" <<'PY'
import os
import plistlib
import re
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

mode, bundle, bundle_id, team_id, version, build, app_name = sys.argv[1:]
app = Path(bundle).resolve(strict=True)
info_path = app / "Contents/Info.plist"
expected = {
    "CFBundleIdentifier": bundle_id,
    "CFBundleName": app_name,
    "CFBundleDisplayName": app_name,
    "CFBundleShortVersionString": version,
    "CFBundleVersion": build,
    "NSHumanReadableCopyright": f"{app_name} changes © 2026 the {app_name} contributors. "
    "Based on CodexBar © 2026 Peter Steinberger. MIT License.",
    "CodexBarTeamID": team_id,
    "CodexBarDefaultsDomain": bundle_id,
    "CFBundleIconFile": "Icon",
    "NSCalendarsFullAccessUsageDescription": f"{app_name} shows your next calendar event beside the Dock.",
    "NSAppleEventsUsageDescription": f"{app_name} opens your terminal app to run the command you chose.",
    "SUEnableAutomaticChecks": False,
    "SUAutomaticallyUpdate": False,
    "TokenBarFeatures": True,
}
# No update feed, and no key to verify updates from upstream's feed.
absent = ("SUFeedURL", "SUPublicEDKey")


def load_plist(path):
    with path.open("rb") as handle:
        return plistlib.load(handle)


def replace_plist(path, value, fmt):
    permissions = stat.S_IMODE(path.stat().st_mode)
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=".tokenbar-", delete=False) as handle:
        temporary = Path(handle.name)
        try:
            plistlib.dump(value, handle, fmt=fmt)
            handle.close()
            temporary.chmod(permissions)
            os.replace(temporary, path)
        finally:
            if temporary.exists():
                temporary.unlink()


# Match app-owned localization tables, including SwiftPM copies. Preserve lookup keys
# and technical identifiers (CodexBarCLI, CodexBar_CodexBarCore), paths, and URLs in translated
# values. The neighbours are checked as ASCII only: Python's \w also matches Han, Kana and Hangul,
# which sit right against the name in CJK text ("打开CodexBar", "CodexBarを開く", "CodexBar가").
# Hyphenated compounds ("CodexBar-owned", "CodexBar-Nutzung") and the Swedish genitive
# ("CodexBars") are renamed too.
name = re.compile(r"(?<![A-Za-z0-9_/.\\-])CodexBar(?=s(?![A-Za-z0-9_])|(?![A-Za-z0-9_/]|\.app))")


# Turkish case suffixes follow the name's last sound. CodexBar's ("…bar") take back vowels; "Best Dock Energy"
# ends in a front vowel ("enerji"), so its suffixes take front vowels and, after a vowel, a buffer consonant.
turkish_suffix = re.compile(r"(?<=Best Dock Energy)(['’])(ın|ı|a|da|dan)(?![a-zçğıöşü])")
turkish_forms = {"ın": "nin", "ı": "yi", "a": "ye", "da": "de", "dan": "den"}


def rename(value, turkish=False):
    if isinstance(value, str):
        renamed = name.sub(app_name, value)
        if turkish:
            renamed = turkish_suffix.sub(lambda match: match[1] + turkish_forms[match[2]], renamed)
        return renamed
    return {key: rename(item, turkish) for key, item in value.items()}


# What macOS calls the app's own pasteboard types. Their identifiers stay: they are never shown, and the code
# declares them.
def type_declarations(info):
    return [item for item in info.get("UTExportedTypeDeclarations", []) if "UTTypeDescription" in item]


def validate_table(table, path):
    error = f"ERROR: Invalid localization table at {path}"
    if not isinstance(table, dict):
        sys.exit(error)
    for entry in table.values():
        if path.suffix == ".strings":
            if not isinstance(entry, str):
                sys.exit(error)
            continue
        if not isinstance(entry, dict) or not isinstance(entry.get("NSStringLocalizedFormatKey"), str):
            sys.exit(error)
        for key, rule in entry.items():
            if key == "NSStringLocalizedFormatKey":
                continue
            if (not isinstance(rule, dict)
                    or not isinstance(rule.get("NSStringFormatSpecTypeKey"), str)
                    or not all(isinstance(value, str) for value in rule.values())):
                sys.exit(error)


if mode == "rewrite":
    info = load_plist(info_path)
    info.update(expected)
    for key in absent:
        info.pop(key, None)
    for item in type_declarations(info):
        item["UTTypeDescription"] = rename(item["UTTypeDescription"])
    replace_plist(info_path, info, plistlib.FMT_XML)

    changed = 0
    resources = app / "Contents/Resources"
    for root in (
        resources,
        resources / "CodexBar_CodexBar.bundle/Contents/Resources",
        resources / "CodexBar_CodexBarCore.bundle/Contents/Resources",
        app / "Contents/Helpers/CodexBar_CodexBarCore.bundle/Contents/Resources",
    ):
        if not root.is_dir() or root.resolve() != root:
            continue
        for directory in sorted(root.glob("*.lproj")):
            if directory.is_symlink() or not directory.is_dir():
                continue
            for filename in ("Localizable.strings", "Localizable.stringsdict"):
                path = directory / filename
                if path.is_symlink() or path.resolve() != path or not path.exists():
                    continue
                if not path.is_file():
                    sys.exit(f"ERROR: Expected a regular localization file at {path}")
                # plutil reads legacy text strings as well as XML and binary plists.
                converted = subprocess.check_output(["plutil", "-convert", "xml1", "-o", "-", str(path)])
                table = plistlib.loads(converted)
                validate_table(table, path)
                renamed = rename(table, turkish=directory.name == "tr.lproj")
                if renamed != table:
                    replace_plist(path, renamed, plistlib.FMT_BINARY)
                    changed += 1
    print(f"Renamed the app in {changed} localization files")

info = load_plist(info_path)
if info.get("CFBundlePackageType") != "APPL" or info.get("CFBundleExecutable") != "CodexBar":
    sys.exit("ERROR: Unexpected app type or executable in staged Info.plist")
for key, value in expected.items():
    actual = info.get(key)
    if type(actual) is not type(value) or actual != value:
        sys.exit(f"ERROR: Unexpected {key} in staged Info.plist")
for key in absent:
    if key in info:
        sys.exit(f"ERROR: {key} is present in staged Info.plist")
if any(name.search(item["UTTypeDescription"]) for item in type_declarations(info)):
    sys.exit("ERROR: An exported type is still described with upstream's name in staged Info.plist")
leftovers = sorted(
    str(path.relative_to(app)) for path in (app / "Contents").rglob("*.bundle")
    if path.name.endswith("Tests.bundle") or path.name == "CodexBar_CodexBarWidget.bundle")
if leftovers:
    sys.exit(f"ERROR: Test or widget resources are still in the staged app: {', '.join(leftovers)}")
if mode == "verify":
    print(f"Verified Info.plist for {bundle_id} version {version} (build {build}): "
          "defaults domain, Calendar purpose, Best Dock Energy features on, no update feed or key, "
          "automatic updates off, and no test or widget resources.")
PY
}

package_plists rewrite

# How each piece of code is signed. With a Team ID: the Hardened Runtime and, unless TOKENBAR_TIMESTAMP=0, a
# secure timestamp. Library validation then needs every nested binary signed by the same team, which this
# script does, so no entitlement turns it off.
# Without a Team ID the Hardened Runtime stays off: the self-signed Token Bar Dev certificate has no Team ID,
# and with `--options runtime` library validation makes dyld refuse the embedded Sparkle framework before
# main ("mapping process and mapped file (non-platform) have different Team IDs").
# Nothing is ever signed with --deep: each piece is signed on its own, nested code first.
if [[ -n "$TEAM" ]]; then
  SIGN_OPTIONS=(--force --options runtime)
  if [[ "$TIMESTAMP" == 1 ]]; then
    SIGN_OPTIONS+=(--timestamp)
  else
    SIGN_OPTIONS+=(--timestamp=none)
  fi
else
  SIGN_OPTIONS=(--force --timestamp=none)
fi
sign() { codesign "${SIGN_OPTIONS[@]}" --sign "$CODESIGN_ID" "$@"; }

# The signature's Team ID, or an empty line for a teamless signature.
signature_team() {
  local description team
  description=$(codesign -dv "$1" 2>&1) || die "Unable to inspect the signature of $1."
  team=$(sed -n 's/^TeamIdentifier=//p' <<<"$description")
  if [[ "$team" == "not set" ]]; then
    printf '\n'
  elif [[ "$team" =~ $prefix_pattern ]]; then
    printf '%s\n' "$team"
  else
    die "Unexpected signature TeamIdentifier on $1."
  fi
}

# Any other Mach-O in Helpers or Frameworks (a future helper or loose library) is signed too, before the
# code that contains it. A nested bundle other than Sparkle would need its own signing order, so it stops here.
is_macho_file() {
  local magic
  magic=$(od -An -N4 -tx1 "$1" 2>/dev/null | tr -d ' \n')
  case "$magic" in
    cffaedfe | feedfacf | cefaedfe | feedface | cafebabe | bebafeca) return 0 ;;
  esac
  return 1
}
EXTRA_CODE=()
while IFS= read -r -d '' file; do
  case "${file#"$APP"/}" in
    Contents/Helpers/CodexBarCLI | Contents/Helpers/CodexBarClaudeWatchdog | Contents/Helpers/TokenBarPauseHelper) continue ;;
  esac
  [[ ! -d "$file" ]] ||
    die "Unexpected nested bundle ${file#"$APP"/}; package_tokenbar.sh does not know how to sign it."
  if is_macho_file "$file"; then
    kind=$(otool -arch all -hv "$file" | awk '$1 ~ /^MH_(MAGIC|CIGAM)/ { print $5; exit }')
    [[ "$kind" == EXECUTE || "$kind" == DYLIB || "$kind" == BUNDLE ]] ||
      die "Unexpected Mach-O ${file#"$APP"/} (${kind:-unreadable})."
    EXTRA_CODE+=("$file")
  fi
done < <(find "$APP/Contents/Helpers" "$APP/Contents/Frameworks" \
  -path "$SPARKLE" -prune -o \
  \( -type d \( -name '*.framework' -o -name '*.app' -o -name '*.xpc' -o -name '*.appex' \) -print0 -prune \) -o \
  -type f -print0 | sort -z -r)

# Sign from the inside out: loose nested code, Sparkle's nested code, the helpers, then the app itself.
for file in ${EXTRA_CODE[@]+"${EXTRA_CODE[@]}"}; do
  printf 'Signing extra nested code: %s\n' "${file#"$APP"/}"
  sign "$file"
done
while IFS= read -r target; do
  sign "$target"
done <<<"$SPARKLE_TARGETS"
for helper in CodexBarCLI CodexBar_CodexBarCore.bundle CodexBarClaudeWatchdog; do
  sign "$APP/Contents/Helpers/$helper"
done
sign --identifier "$PAUSE_HELPER_ID" "$PAUSE_HELPER_APP"

# The signed CLI shows the team codesign actually recorded; it must be the one the certificate named.
SIGNED_TEAM=$(signature_team "$APP/Contents/Helpers/CodexBarCLI")
[[ "$SIGNED_TEAM" == "$TEAM" ]] ||
  die "The signature's Team ID (${SIGNED_TEAM:-none}) differs from the identity's (${TEAM:-none})."
# AppGroupSupport prefers the signature's team, and falls back to CodexBarTeamID for a teamless signature.
GROUP_ID="${TEAM:-$GROUP_PREFIX}.com.steipete.codexbar"
if [[ "$BUNDLE_ID" == *".debug"* ]]; then
  GROUP_ID="$GROUP_ID.debug"
fi
# With the Hardened Runtime, Calendar access (the Calendar widget) and Apple Events (opening a terminal to run
# a command) each need their entitlement as well as the user's consent. docs/token-bar.md says why nothing
# else is needed.
python3 - "$ENTITLEMENTS" "$GROUP_ID" "${TEAM:+hardened}" <<'PY'
import plistlib
import sys

path, group, hardened = sys.argv[1:]
entitlements = {"com.apple.security.application-groups": [group]}
if hardened:
    entitlements["com.apple.security.automation.apple-events"] = True
    entitlements["com.apple.security.personal-information.calendars"] = True
with open(path, "wb") as handle:
    plistlib.dump(entitlements, handle)
PY
sign --entitlements "$ENTITLEMENTS" "$APP"

requirement="identifier \"$BUNDLE_ID\""
if [[ "$CODESIGN_ID" != "-" ]]; then
  requirement+=" and certificate leaf = H\"$CODESIGN_ID\""
fi
codesign --verify --deep --strict --verbose=1 "$APP"
codesign --verify --strict -R "=$requirement" "$APP"
helper_requirement="identifier \"$PAUSE_HELPER_ID\""
if [[ "$CODESIGN_ID" != "-" ]]; then
  helper_requirement+=" and certificate leaf = H\"$CODESIGN_ID\""
fi
codesign --verify --strict -R "=$helper_requirement" "$PAUSE_HELPER_APP"
printf 'Verified the app signing requirement and the embedded pause helper (%s).\n' "$PAUSE_HELPER_ID"
package_plists verify
[[ "$(signature_team "$APP")" == "$TEAM" ]] || die "App signature team differs from the signed helper's team."
[[ "$(signature_team "$PAUSE_HELPER_APP")" == "$TEAM" ]] ||
  die "Pause helper signature team differs from the app's team."

# Every piece of code carries the Hardened Runtime exactly when a Team ID signed it, and the app a secure
# timestamp when one was asked for.
check_runtime() {
  local description flags
  description=$(codesign -dv "$1" 2>&1) || die "Unable to inspect the signature of $1."
  flags=$(sed -n 's/^CodeDirectory .*flags=0x[0-9a-fA-F]*(\([^)]*\)).*/\1/p' <<<"$description")
  if [[ -n "$TEAM" ]]; then
    [[ ",$flags," == *",runtime,"* ]] || die "Missing the Hardened Runtime on ${1#"$APP"/}."
  else
    [[ ",$flags," != *",runtime,"* ]] || die "Unexpected Hardened Runtime on ${1#"$APP"/}."
  fi
}
RUNTIME_TARGETS=("$APP" "$APP/Contents/Helpers/CodexBarCLI" "$APP/Contents/Helpers/CodexBarClaudeWatchdog"
  "$PAUSE_HELPER_APP" ${EXTRA_CODE[@]+"${EXTRA_CODE[@]}"})
while IFS= read -r target; do
  [[ -d "$target" ]] || RUNTIME_TARGETS+=("$target")
done <<<"$SPARKLE_TARGETS"
for target in "${RUNTIME_TARGETS[@]}"; do
  check_runtime "$target"
done
if [[ -n "$TEAM" && "$TIMESTAMP" == 1 ]]; then
  # The Timestamp= line only appears at verbosity 2 (-dvv); at -dv it is never printed. Capture the output first:
  # with pipefail, `codesign … | grep -q` fails whenever grep exits early and codesign gets SIGPIPE.
  signature_details=$(codesign -dvv "$APP" 2>&1) || die "Unable to inspect the signature of $APP."
  grep -q '^Timestamp=' <<<"$signature_details" || die "The app signature has no secure timestamp."
  printf 'Verified the Hardened Runtime on %d pieces of code, and the secure timestamp.\n' "${#RUNTIME_TARGETS[@]}"
elif [[ -n "$TEAM" ]]; then
  printf 'Verified the Hardened Runtime on %d pieces of code (no timestamp requested).\n' "${#RUNTIME_TARGETS[@]}"
fi

codesign --display --entitlements - --xml "$APP" > "$STAGE/signed-entitlements.plist" 2>"$STAGE/codesign.err" ||
  die "Unable to read the signed entitlements: $(cat "$STAGE/codesign.err")"
python3 - "$STAGE/signed-entitlements.plist" "$ENTITLEMENTS" "$GROUP_ID" <<'PY'
import plistlib
import sys

path, requested, group = sys.argv[1:]
with open(path, "rb") as handle:
    entitlements = plistlib.load(handle)
with open(requested, "rb") as handle:
    expected = plistlib.load(handle)
if entitlements != expected or entitlements.get("com.apple.security.application-groups") != [group]:
    sys.exit(f"ERROR: Signed entitlements disagree with AppGroupSupport (expected {group}).")
print(f"Verified signed app group: {group}")
others = sorted(key for key in entitlements if key != "com.apple.security.application-groups")
if others:
    print(f"Verified signed entitlements: {', '.join(others)}")
PY

# Both of upstream's icons (Icon.icns, and Icon-classic.icns, which the app shows before macOS 26) are Token
# Bar's, as sealed in the signature.
icon_hash=$(shasum -a 256 < "$ICON_SOURCE" | cut -d' ' -f1)
for icon in Icon.icns Icon-classic.icns; do
  [[ -f "$APP/Contents/Resources/$icon" && ! -L "$APP/Contents/Resources/$icon" ]] ||
    die "Missing Contents/Resources/$icon in the staged app."
  [[ "$(shasum -a 256 < "$APP/Contents/Resources/$icon" | cut -d' ' -f1)" == "$icon_hash" ]] ||
    die "Contents/Resources/$icon is not Best Dock Energy's icon."
done
printf "Verified Best Dock Energy's icon in Icon.icns and Icon-classic.icns (sha256 %s).\n" "${icon_hash:0:12}"

# The licence notices a shared build must carry, as sealed in the signature. Upstream's resources copy puts them
# there; an input bundle built before they last changed has to be rebuilt.
cmp -s "$NOTICES_SOURCE" "$APP/Contents/Resources/TokenBar/THIRD_PARTY_NOTICES.txt" ||
  die "Contents/Resources/TokenBar/THIRD_PARTY_NOTICES.txt is missing or out of date; rebuild the input app."
printf 'Verified the licence and third-party notices in Contents/Resources/TokenBar.\n'

# Notarization: TOKENBAR_NOTARIZE=1, Developer ID only. The credentials are a notarytool keychain profile the owner
# creates once:
#   xcrun notarytool store-credentials <profile> --apple-id <apple-id> --team-id <TEAMID>

# Submits one archive and waits. notarytool can exit 0 for a rejected submission, so the verdict is read from its
# JSON output, and anything but "Accepted" prints Apple's log for the submission.
notarize() {
  local archive="$1" result="$STAGE/notary-result.json" code=0 fields status id
  printf 'Submitting %s for notarization; this usually takes a few minutes.\n' "${archive##*/}"
  xcrun notarytool submit "$archive" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json \
    >"$result" || code=$?
  fields=$(python3 - "$result" <<'PY'
import json
import re
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        reply = json.load(handle)
except (OSError, ValueError):
    reply = {}
reply = reply if isinstance(reply, dict) else {}
status = re.sub(r"[^A-Za-z ]", "", str(reply.get("status", "")))
submission = re.sub(r"[^A-Za-z0-9-]", "", str(reply.get("id", "")))
print(status or "unknown")
print(submission)
PY
  ) || die "Unable to read notarytool's reply."
  status="${fields%%$'\n'*}"
  id=""
  [[ "$fields" != *$'\n'* ]] || id="${fields#*$'\n'}"
  if [[ "$code" != 0 || "$status" != Accepted ]]; then
    cat "$result" >&2
    if [[ -n "$id" ]]; then
      printf '\nNotarization log for submission %s:\n' "$id" >&2
      xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" >&2 ||
        printf 'Unable to fetch the log; try: xcrun notarytool log %s --keychain-profile %s\n' \
          "$id" "$NOTARY_PROFILE" >&2
    fi
    die "Notarization of ${archive##*/} failed (status: $status)."
  fi
  printf 'Notarization accepted %s (submission %s).\n' "${archive##*/}" "$id"
}

staple() {
  xcrun stapler staple "$1" || die "Unable to staple the notarization ticket to ${1##*/}."
  xcrun stapler validate "$1" || die "The stapled ticket on ${1##*/} does not validate."
}

# Gatekeeper must accept it, and as notarized: "accepted" from another source would not pass on a friend's Mac.
assess() {
  local target="$1" verdict
  shift
  verdict=$(spctl -a "$@" -vv "$target" 2>&1) || die "Gatekeeper rejects ${target##*/}: $verdict"
  printf '%s\n' "$verdict"
  grep -q ': accepted$' <<<"$verdict" && grep -qx 'source=Notarized Developer ID' <<<"$verdict" ||
    die "Gatekeeper does not report ${target##*/} as accepted, source=Notarized Developer ID."
}

# The app is notarized and stapled first, so that the copies in the downloads carry its ticket.
DOWNLOADS=()
if [[ "$NOTARIZE" == 1 ]]; then
  UPLOAD="$STAGE/$FILE_NAME-$VERSION-upload.zip"
  ditto -c -k --keepParent "$APP" "$UPLOAD"
  notarize "$UPLOAD"
  staple "$APP"
  assess "$APP" -t exec

  mkdir "$STAGE/downloads" "$STAGE/share"
  ditto "$APP" "$STAGE/share/$APP_NAME.app"
  cp "$ROOT/LICENSE" "$STAGE/share/LICENSE.txt"
  cp "$NOTICES_SOURCE" "$STAGE/share/THIRD_PARTY_NOTICES.txt"
  ditto -c -k --sequesterRsrc "$STAGE/share" "$STAGE/downloads/$FILE_NAME-$VERSION.zip"
  DOWNLOADS+=("$FILE_NAME-$VERSION.zip")

  if [[ "$DMG" == 1 ]]; then
    # The app beside its notices and an Applications link, to drag one onto the other.
    ln -s /Applications "$STAGE/share/Applications"
    IMAGE="$STAGE/downloads/$FILE_NAME-$VERSION.dmg"
    hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE/share" -fs HFS+ -format UDZO "$IMAGE" ||
      die "Unable to create the disk image."
    codesign --force --timestamp --sign "$CODESIGN_ID" "$IMAGE" || die "Unable to sign the disk image."
    codesign --verify --strict "$IMAGE" || die "The disk image's signature does not verify."
    notarize "$IMAGE"
    staple "$IMAGE"
    assess "$IMAGE" -t open --context context:primary-signature
    DOWNLOADS+=("$FILE_NAME-$VERSION.dmg")
  fi
  printf 'Notarized and stapled.\n'
fi

# macOS can exchange two directories on the same filesystem atomically. On failure
# the old output stays put. After an exchange the stage cleanup removes the old copy.
python3 - "$APP" "$OUTPUT" <<'PY'
import ctypes
import errno
import os
import sys
from pathlib import Path

stage, output = map(Path, sys.argv[1:])
rename = ctypes.CDLL(None, use_errno=True).renamex_np
rename.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
rename.restype = ctypes.c_int
RENAME_SWAP = 0x02
RENAME_EXCL = 0x04
paths = (os.fsencode(stage), os.fsencode(output))
if rename(*paths, RENAME_EXCL) != 0:
    error = ctypes.get_errno()
    if error != errno.EEXIST:
        sys.exit(f"ERROR: Cannot publish {output}: {os.strerror(error)}")
    if output.is_symlink() or not output.is_dir():
        sys.exit(f"ERROR: Expected a real output directory at {output}")
    if rename(*paths, RENAME_SWAP) != 0:
        sys.exit(f"ERROR: Cannot replace {output}: {os.strerror(ctypes.get_errno())}")
PY
printf 'Created %s\n' "$OUTPUT"
if [[ "$NOTARIZE" == 1 ]]; then
  mkdir -p "$DIST"
  for download in "${DOWNLOADS[@]}"; do
    mv -f "$STAGE/downloads/$download" "$DIST/$download"
    checksum=$(shasum -a 256 < "$DIST/$download" | cut -d' ' -f1)
    printf 'Created %s\nSHA-256 %s  %s\n' "$DIST/$download" "$checksum" "$download"
  done
  if [[ "$DMG" == 0 && -e "$DIST/$FILE_NAME-$VERSION.dmg" ]]; then
    printf 'Note: %s is from an earlier run; do not share it as this build.\n' "$DIST/$FILE_NAME-$VERSION.dmg" >&2
  fi
fi
if [[ "$DEVELOPER_ID" == 0 ]]; then
  printf '%s\n' "$LOCAL_NOTE" >&2
fi
