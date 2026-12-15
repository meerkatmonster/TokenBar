#!/bin/bash
# Used only on an ephemeral GitHub Actions runner. Never export a developer's local keychain.
set -euo pipefail
set +x
umask 077
: "${RUNNER_TEMP:?This script requires an Actions runner}"
KEYCHAIN="$RUNNER_TEMP/tokenbar-release.keychain-db"
ORIGINAL="$RUNNER_TEMP/tokenbar-original-keychains"
DEFAULT="$RUNNER_TEMP/tokenbar-original-default-keychain"
P12="$RUNNER_TEMP/tokenbar-signing.p12"
P8="$RUNNER_TEMP/tokenbar-notary.p8"

case "${1:-}" in
    setup)
        : "${TOKENBAR_SIGNING_P12:?Missing TOKENBAR_SIGNING_P12}"
        : "${TOKENBAR_SIGNING_P12_PASSWORD:?Missing TOKENBAR_SIGNING_P12_PASSWORD}"
        : "${TOKENBAR_SIGNING_IDENTITY:?Missing TOKENBAR_SIGNING_IDENTITY}"
        : "${TOKENBAR_ASC_KEY_ID:?Missing TOKENBAR_ASC_KEY_ID}"
        : "${TOKENBAR_ASC_ISSUER_ID:?Missing TOKENBAR_ASC_ISSUER_ID}"
        : "${TOKENBAR_ASC_PRIVATE_KEY_P8:?Missing TOKENBAR_ASC_PRIVATE_KEY_P8}"
        [[ "$TOKENBAR_SIGNING_IDENTITY" == "Developer ID Application: "* ]] || {
            echo 'A Developer ID Application identity is required.' >&2
            exit 1
        }
        security list-keychains -d user > "$ORIGINAL"
        security default-keychain -d user > "$DEFAULT"
        password=$(openssl rand -hex 32)
        printf '%s' "$TOKENBAR_SIGNING_P12" | base64 --decode > "$P12"
        printf '%s' "$TOKENBAR_ASC_PRIVATE_KEY_P8" > "$P8"
        security create-keychain -p "$password" "$KEYCHAIN"
        security set-keychain-settings -lut 21600 "$KEYCHAIN"
        security unlock-keychain -p "$password" "$KEYCHAIN"
        security import "$P12" -k "$KEYCHAIN" -P "$TOKENBAR_SIGNING_P12_PASSWORD" \
            -T /usr/bin/codesign -T /usr/bin/security >/dev/null
        security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$KEYCHAIN" >/dev/null
        python3 - "$KEYCHAIN" "$ORIGINAL" <<'PY'
import pathlib
import shlex
import subprocess
import sys
subprocess.run(['security', 'list-keychains', '-d', 'user', '-s', sys.argv[1],
                *shlex.split(pathlib.Path(sys.argv[2]).read_text())], check=True)
PY
        security default-keychain -d user -s "$KEYCHAIN"
        xcrun notarytool store-credentials tokenbar-ci --keychain "$KEYCHAIN" \
            --key "$P8" --key-id "$TOKENBAR_ASC_KEY_ID" --issuer "$TOKENBAR_ASC_ISSUER_ID"
        rm -f "$P12" "$P8"
        ;;
    cleanup)
        # Try every cleanup step even if restoring the search list fails.
        status=0
        if [[ -f "$ORIGINAL" ]]; then
            python3 - "$ORIGINAL" <<'PY' || status=1
import pathlib
import shlex
import subprocess
import sys
subprocess.run(['security', 'list-keychains', '-d', 'user', '-s',
                *shlex.split(pathlib.Path(sys.argv[1]).read_text())], check=True)
PY
        fi
        if [[ -f "$DEFAULT" ]]; then
            python3 - "$DEFAULT" <<'PY' || status=1
import pathlib
import shlex
import subprocess
import sys
subprocess.run(['security', 'default-keychain', '-d', 'user', '-s',
                *shlex.split(pathlib.Path(sys.argv[1]).read_text())], check=True)
PY
        fi
        if [[ -f "$KEYCHAIN" ]]; then
            security delete-keychain "$KEYCHAIN" || status=1
        fi
        rm -f "$P12" "$P8" "$ORIGINAL" "$DEFAULT"
        exit "$status"
        ;;
    *)
        echo 'Usage: tokenbar_ci_signing.sh setup|cleanup' >&2
        exit 1
        ;;
esac
