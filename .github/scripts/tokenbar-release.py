#!/usr/bin/env python3
"""Token Bar's independent release policy; no Sparkle or Homebrew mutations."""

import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
DIST = ROOT / "dist"
CREDENTIALS = (
    "TOKENBAR_SIGNING_P12",
    "TOKENBAR_SIGNING_P12_PASSWORD",
    "TOKENBAR_SIGNING_IDENTITY",
    "TOKENBAR_ASC_KEY_ID",
    "TOKENBAR_ASC_ISSUER_ID",
    "TOKENBAR_ASC_PRIVATE_KEY_P8",
    "TOKENBAR_RELEASE_RUNNER",
)


def run(*args):
    return subprocess.check_output(args, text=True).strip()


def version(value):
    # A distinct tag namespace must never trigger upstream's v* release workflow.
    if not re.fullmatch(r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)", value):
        raise ValueError("Token Bar version must be X.Y.Z without leading zeroes")
    return value


def assets(value):
    value = version(value)
    return [f"TokenBar-{value}.dmg", f"TokenBar-{value}.zip",
            "THIRD_PARTY_NOTICES.txt", "RELEASE-NOTES.md", "SOURCE.json", "SHA256SUMS"]


def digest(path):
    checksum = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            checksum.update(chunk)
    return checksum.hexdigest()


def credentials(env):
    missing = [key for key in CREDENTIALS if not env.get(key, "").strip()]
    if missing:
        raise ValueError("Configure these GitHub Actions secrets/variables: " + ", ".join(missing))
    if not env["TOKENBAR_SIGNING_IDENTITY"].startswith("Developer ID Application: "):
        raise ValueError("TOKENBAR_SIGNING_IDENTITY must name a Developer ID Application certificate")


def source():
    value = version(os.environ["TOKENBAR_VERSION"])
    if os.environ.get("GITHUB_REF") != "refs/heads/main":
        raise ValueError("Dispatch Token Bar releases from main only")
    sha = run("git", "rev-parse", "HEAD")
    if sha != os.environ.get("GITHUB_SHA"):
        raise ValueError("Checkout does not match the dispatched commit")
    with open(os.environ["GITHUB_OUTPUT"], "a") as stream:
        stream.write(f"sha={sha}\nversion={value}\n")


def require_ci():
    repo = os.environ["GITHUB_REPOSITORY"]
    sha = os.environ["GITHUB_SHA"]
    runs = json.loads(run("gh", "api", f"repos/{repo}/actions/workflows/ci.yml/runs"
                         f"?event=push&branch=main&head_sha={sha}&per_page=100"))["workflow_runs"]
    matching = [entry for entry in runs if entry["head_sha"] == sha and entry["event"] == "push"
                and entry["head_branch"] == "main" and entry["head_repository"]["full_name"] == repo]
    latest = max(matching, key=lambda entry: entry["id"], default=None)
    if not latest or latest["status"] != "completed" or latest["conclusion"] != "success":
        raise ValueError("Publication requires successful push CI for this exact main commit")


def check_metadata(info, value, build):
    expected = {
        "CFBundleIdentifier": "dev.tokenbar.TokenBar",
        "CFBundleShortVersionString": value,
        "CFBundleVersion": build,
        "TokenBarFeatures": True,
        "LSMinimumSystemVersion": "14.0",
    }
    for key, wanted in expected.items():
        if info.get(key) != wanted:
            raise ValueError(f"Token Bar metadata mismatch: {key}")
    if any(info.get(key) for key in ("SUFeedURL", "SUPublicEDKey", "SUEnableAutomaticChecks",
                                       "SUAutomaticallyUpdate")):
        raise ValueError("Token Bar must not use upstream's updater")


def bundle_manifest(app):
    entries = []
    for path in sorted(app.rglob("*")):
        name = str(path.relative_to(app))
        if path.is_symlink():
            entries.append((name, "symlink", os.readlink(path)))
        elif path.is_file():
            entries.append((name, "file", path.stat().st_mode & 0o111, digest(path)))
        elif path.is_dir():
            entries.append((name, "directory"))
        else:
            raise ValueError(f"Unexpected bundle entry: {name}")
    return entries


def verify_app(app, value, build):
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    check_metadata(info, value, build)
    run("codesign", "--verify", "--deep", "--strict", str(app))
    run("xcrun", "stapler", "validate", str(app))
    run("spctl", "-a", "-t", "exec", "-vv", str(app))
    for executable in ("MacOS/CodexBar", "Helpers/CodexBarCLI", "Helpers/TokenBarPauseHelper",
                       "Helpers/CodexBarClaudeWatchdog"):
        architectures = set(run("lipo", "-archs", str(app / "Contents" / executable)).split())
        if architectures != {"arm64", "x86_64"}:
            raise ValueError(f"Not universal: {executable}")
    return bundle_manifest(app)


def payload():
    value = version(os.environ["TOKENBAR_VERSION"])
    sha = run("git", "rev-parse", "HEAD")
    build = run("git", "rev-list", "--count", "HEAD")
    archive = DIST / f"TokenBar-{value}.zip"
    image = DIST / f"TokenBar-{value}.dmg"
    notices = ROOT / "Sources/CodexBar/Resources/TokenBar/THIRD_PARTY_NOTICES.txt"
    with tempfile.TemporaryDirectory() as directory:
        extracted = Path(directory) / "extracted"
        run("ditto", "-x", "-k", str(archive), str(extracted))
        zip_hash = verify_app(extracted / "Token Bar.app", value, build)
        if (extracted / "THIRD_PARTY_NOTICES.txt").read_bytes() != notices.read_bytes():
            raise ValueError("ZIP notices differ from source")
        run("codesign", "--verify", "--strict", str(image))
        run("xcrun", "stapler", "validate", str(image))
        run("spctl", "-a", "-t", "open", "--context", "context:primary-signature", "-vv", str(image))
        mount = Path(directory) / "image"
        run("hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", str(mount), str(image))
        try:
            if verify_app(mount / "Token Bar.app", value, build) != zip_hash:
                raise ValueError("ZIP and DMG contain different apps")
            if (mount / "THIRD_PARTY_NOTICES.txt").read_bytes() != notices.read_bytes():
                raise ValueError("DMG notices differ from source")
            if os.readlink(mount / "Applications") != "/Applications":
                raise ValueError("DMG is missing its Applications link")
        finally:
            run("hdiutil", "detach", str(mount))
    shutil.copyfile(notices, DIST / "THIRD_PARTY_NOTICES.txt")
    (DIST / "SOURCE.json").write_text(json.dumps({"sha": sha, "version": value, "build": build}, indent=2) + "\n")
    (DIST / "RELEASE-NOTES.md").write_text(
        f"# Token Bar {value}\n\n"
        "Token Bar is a fork of CodexBar with usage panels and optional system widgets beside the macOS Dock.\n\n"
        "## Install\n\n"
        "- Requires macOS 14 or later. Supports Apple silicon and Intel Macs.\n"
        f"- Download **TokenBar-{value}.dmg**, open it, and drag **Token Bar** into **Applications**.\n"
        "- Open Token Bar and grant Accessibility so the panels can follow the Dock.\n"
        "- Calendar access is optional. Enable it from the Calendar widget's menu.\n"
        "- Use your own provider accounts. The default Claude/Codex sources require their CLI installed and signed in.\n"
        "- Token Bar appears in the menu bar and beside the Dock, without its own Dock icon.\n\n"
        "## Updates and attribution\n\n"
        "Updates are manual: quit Token Bar and replace the app in Applications with a newer download.\n"
        "Developer ID signed and notarized by Apple. See SHA256SUMS to verify the downloads.\n"
        "Based on CodexBar by Peter Steinberger (MIT). See THIRD_PARTY_NOTICES.txt.\n"
        "Not affiliated with or supported by CodexBar or the providers it displays.\n\n"
        f"Source commit: `{sha}`. Build: `{build}`.\n"
    )
    names = assets(value)
    if {entry.name for entry in DIST.iterdir()} != set(names) - {"SHA256SUMS"}:
        raise ValueError("Unexpected files in release payload")
    (DIST / "SHA256SUMS").write_text("".join(f"{digest(DIST / name)}  {name}\n" for name in names[:-1]))


def verify_inventory(directory, value, sha):
    names = assets(value)
    if {entry.name for entry in directory.iterdir()} != set(names):
        raise ValueError("Release inventory differs from expected Token Bar assets")
    for name in names:
        if not (directory / name).is_file() or (directory / name).is_symlink():
            raise ValueError("Release assets must be ordinary files")
    recorded = json.loads((directory / "SOURCE.json").read_text())
    if recorded.get("sha") != sha or recorded.get("version") != value:
        raise ValueError("Release provenance does not match requested source/version")
    expected = "".join(f"{digest(directory / name)}  {name}\n" for name in names[:-1])
    if (directory / "SHA256SUMS").read_text() != expected:
        raise ValueError("Release checksums do not match")


def publish():
    value = version(os.environ["TOKENBAR_VERSION"])
    sha = os.environ["RELEASE_SHA"]
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        raise ValueError("Expected a complete source commit SHA")
    verify_inventory(DIST, value, sha)
    repo = os.environ["GITHUB_REPOSITORY"]
    tag = f"tokenbar-v{value}"
    # Fail closed on API errors and existing releases (including private drafts) or tags.
    releases = json.loads(run("gh", "api", "--paginate", "--slurp", f"repos/{repo}/releases"))
    if any(release["tag_name"] == tag for page in releases for release in page):
        raise ValueError(f"Release {tag} already exists; inspect it rather than overwriting")
    refs = json.loads(run("gh", "api", f"repos/{repo}/git/matching-refs/tags/{tag}"))
    if any(ref["ref"] == f"refs/tags/{tag}" for ref in refs):
        raise ValueError(f"Tag {tag} already exists; inspect it rather than overwriting")
    run("gh", "release", "create", tag, "--repo", repo, "--target", sha, "--draft",
        "--title", f"Token Bar {value}", "--notes-file", str(DIST / "RELEASE-NOTES.md"))
    run("gh", "release", "upload", tag, "--repo", repo, *(str(DIST / name) for name in assets(value)))
    with tempfile.TemporaryDirectory() as directory:
        run("gh", "release", "download", tag, "--repo", repo, "--dir", directory)
        verify_inventory(Path(directory), value, sha)
        for name in assets(value):
            if digest(Path(directory) / name) != digest(DIST / name):
                raise ValueError(f"Uploaded release asset differs: {name}")
    run("gh", "release", "edit", tag, "--repo", repo, "--draft=false", "--latest")
    print(run("gh", "release", "view", tag, "--repo", repo, "--json", "url", "--jq", ".url"))


if __name__ == "__main__":
    commands = {"source": source, "credentials": lambda: credentials(os.environ),
                "ci": require_ci, "payload": payload, "publish": publish}
    try:
        commands[sys.argv[1]]()
    except (ValueError, KeyError, IndexError, subprocess.CalledProcessError) as error:
        sys.exit(f"ERROR: {error}")
