#!/usr/bin/env bash
# Packages the fork as "Token Bar.app".
#
# Builds with the upstream packaging script, then rebrands the result so it can live beside an
# official CodexBar install: its own bundle identifier, its own app-group prefix, no widget
# extension, no test or widget resources, no update feed, and a stable local signature so Keychain
# and Accessibility grants survive rebuilds. It also marks the bundle with `TokenBarFeatures`, which
# is what turns the Dock panels on: other builds of this source behave like CodexBar.
# Everything happens in a stage under .build; the previous output is replaced only after the
# staged bundle passes signature, Info.plist, and entitlement checks.
# It also embeds TokenBarPauseHelper in Contents/Helpers, signed with the same identity: the crash helper that
# resumes paused Orca agents if Token Bar dies while they are frozen.
#
#   Scripts/package_tokenbar.sh [debug|release]      (default: release)
#
# Environment:
#   TOKENBAR_IDENTITY        exact name or SHA-1 fingerprint (default: "Token Bar Dev"; "-" for ad-hoc)
#   TOKENBAR_BUNDLE_ID       bundle identifier (default: dev.tokenbar.TokenBar); not under com.steipete,
#                            and one containing ".debug" gets the debug app group, as AppGroupSupport does
#   TOKENBAR_GROUP_PREFIX    app-group fallback prefix for teamless signatures (default: TOKENBAR01)
#   TOKENBAR_VERSION         marketing version shown in the app (default: 1.0)
#   TOKENBAR_BUILD           build number (default: 1)
#   TOKENBAR_SKIP_BUILD      1 reuses an existing CodexBar.app; 0 (default) builds one
#   TOKENBAR_INPUT_APP       path to the existing bundle when skipping the build
#   TOKENBAR_PAUSE_HELPER    path to a built TokenBarPauseHelper to embed (default: build it with SwiftPM)
set -euo pipefail
export LC_ALL=C

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
(( $# <= 1 )) || die "Expected at most one argument: debug or release."
CONF="${1:-release}"
[[ "$CONF" == debug || "$CONF" == release ]] || die "Invalid configuration '$CONF' (expected debug or release)."
IDENTITY="${TOKENBAR_IDENTITY-Token Bar Dev}"
BUNDLE_ID="${TOKENBAR_BUNDLE_ID-dev.tokenbar.TokenBar}"
GROUP_PREFIX="${TOKENBAR_GROUP_PREFIX-TOKENBAR01}"
VERSION="${TOKENBAR_VERSION-1.0}"
BUILD="${TOKENBAR_BUILD-1}"
SKIP_BUILD="${TOKENBAR_SKIP_BUILD:-0}"
SOURCE_APP="${TOKENBAR_INPUT_APP-$ROOT/CodexBar.app}"
OUTPUT="$ROOT/Token Bar.app"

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
[[ "$BUILD" =~ $version_pattern ]] || die "Invalid TOKENBAR_BUILD (expected 1 to 3 dot-separated decimal components)."
[[ "$SKIP_BUILD" == 0 || "$SKIP_BUILD" == 1 ]] || die "Invalid TOKENBAR_SKIP_BUILD (expected 0 or 1)."
[[ "$SKIP_BUILD" == 1 || -z "${TOKENBAR_INPUT_APP+x}" ]] || die "TOKENBAR_INPUT_APP requires TOKENBAR_SKIP_BUILD=1."
if [[ "$SKIP_BUILD" == 1 && $# -eq 1 ]]; then
  printf 'Note: TOKENBAR_SKIP_BUILD=1 reuses the input bundle as built; the %s argument is not used.\n' "$CONF" >&2
fi

resolve_identity() {
  if [[ "$IDENTITY" == "-" ]]; then
    printf '%s\n' -
    return
  fi

  local identities line fingerprint name annotation selected="" unusable=""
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
  done <<<"$identities"
  [[ -n "$selected" || -z "$unusable" ]] || die "Code-signing identity '$IDENTITY' cannot sign: $unusable."
  [[ -n "$selected" ]] || die "Code-signing identity not found: '$IDENTITY'."
  printf '%s\n' "$selected"
}

CODESIGN_ID=$(resolve_identity)
if [[ "$SKIP_BUILD" != "1" ]]; then
  CODEXBAR_SIGNING=adhoc APP_TEAM_ID="$GROUP_PREFIX" "$ROOT/Scripts/package_app.sh" "$CONF"
fi

# The pause helper: built for the same architectures as the app (ARCHES, default the host's).
build_pause_helper() {
  local arch bin
  local -a arches slices=()
  read -r -a arches <<<"${ARCHES:-$(uname -m)}"
  for arch in "${arches[@]}"; do
    swift build -c "$CONF" --arch "$arch" --product TokenBarPauseHelper >&2 ||
      die "Unable to build TokenBarPauseHelper for $arch."
    bin=$(swift build -c "$CONF" --arch "$arch" --show-bin-path) || die "Unable to locate the $arch build products."
    slices+=("$bin/TokenBarPauseHelper")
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
APP="$STAGE/CodexBar.app"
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

# The crash helper Token Bar starts in its own session when it pauses agents.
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

package_plists() {
  python3 - "$1" "$APP" "$BUNDLE_ID" "$GROUP_PREFIX" "$VERSION" "$BUILD" <<'PY'
import os
import plistlib
import re
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

mode, bundle, bundle_id, group_prefix, version, build = sys.argv[1:]
app = Path(bundle).resolve(strict=True)
info_path = app / "Contents/Info.plist"
expected = {
    "CFBundleIdentifier": bundle_id,
    "CFBundleName": "Token Bar",
    "CFBundleDisplayName": "Token Bar",
    "CFBundleShortVersionString": version,
    "CFBundleVersion": build,
    "NSHumanReadableCopyright": "Token Bar is a fork of CodexBar. © 2026 Peter Steinberger. MIT License.",
    "CodexBarTeamID": group_prefix,
    "CodexBarDefaultsDomain": bundle_id,
    "NSCalendarsFullAccessUsageDescription": "Token Bar shows your next calendar event beside the Dock.",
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


def rename(value):
    if isinstance(value, str):
        return name.sub("Token Bar", value)
    return {key: rename(item) for key, item in value.items()}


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
                renamed = rename(table)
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
leftovers = sorted(
    str(path.relative_to(app)) for path in (app / "Contents").rglob("*.bundle")
    if path.name.endswith("Tests.bundle") or path.name == "CodexBar_CodexBarWidget.bundle")
if leftovers:
    sys.exit(f"ERROR: Test or widget resources are still in the staged app: {', '.join(leftovers)}")
if mode == "verify":
    print(f"Verified Info.plist for {bundle_id} version {version} (build {build}): "
          "defaults domain, Calendar purpose, Token Bar features on, no update feed or key, "
          "automatic updates off, and no test or widget resources.")
PY
}

package_plists rewrite

# Hardened Runtime stays off for this local package. The self-signed Token Bar Dev
# certificate has no Team ID, so with `--options runtime` library validation makes dyld
# refuse the embedded Sparkle framework before main ("mapping process and mapped file
# (non-platform) have different Team IDs"). Adding com.apple.security.cs.disable-library-validation
# lets the process start, but the runtime would then also need the calendars
# (personal-information) and Apple Events entitlements for the calendar widget and
# Terminal launching, and no isolated check covers that startup path. Enable it with a
# signing identity that carries a Team ID.
sign() { codesign --force --timestamp=none --sign "$CODESIGN_ID" "$@"; }

signature_team() {
  local description team
  description=$(codesign -dv "$1" 2>&1) || die "Unable to inspect the signature of $1."
  team=$(sed -n 's/^TeamIdentifier=//p' <<<"$description")
  if [[ "$team" == "not set" ]]; then
    printf '%s\n' "$GROUP_PREFIX"
  elif [[ "$team" =~ $prefix_pattern ]]; then
    printf '%s\n' "$team"
  else
    die "Unexpected signature TeamIdentifier on $1."
  fi
}

# Sign from the inside out: Sparkle's nested code, the helpers, then the app itself.
while IFS= read -r target; do
  sign "$target"
done <<<"$SPARKLE_TARGETS"
for helper in CodexBarCLI CodexBar_CodexBarCore.bundle CodexBarClaudeWatchdog; do
  sign "$APP/Contents/Helpers/$helper"
done
sign --identifier "$PAUSE_HELPER_ID" "$PAUSE_HELPER_APP"

# AppGroupSupport prefers the signature's team. The CLI is already signed by the
# chosen identity, so use its team to derive the pending app signature's group.
TEAM=$(signature_team "$APP/Contents/Helpers/CodexBarCLI")
GROUP_ID="$TEAM.com.steipete.codexbar"
if [[ "$BUNDLE_ID" == *".debug"* ]]; then
  GROUP_ID="$GROUP_ID.debug"
fi
python3 - "$ENTITLEMENTS" "$GROUP_ID" <<'PY'
import plistlib
import sys

with open(sys.argv[1], "wb") as handle:
    plistlib.dump({"com.apple.security.application-groups": [sys.argv[2]]}, handle)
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
codesign --display --entitlements - --xml "$APP" > "$STAGE/signed-entitlements.plist" 2>"$STAGE/codesign.err" ||
  die "Unable to read the signed entitlements: $(cat "$STAGE/codesign.err")"
python3 - "$STAGE/signed-entitlements.plist" "$GROUP_ID" <<'PY'
import plistlib
import sys

path, group = sys.argv[1:]
with open(path, "rb") as handle:
    entitlements = plistlib.load(handle)
if entitlements != {"com.apple.security.application-groups": [group]}:
    sys.exit(f"ERROR: Signed entitlements disagree with AppGroupSupport (expected {group}).")
print(f"Verified signed app group: {group}")
PY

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
