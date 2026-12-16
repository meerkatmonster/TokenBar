#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$ROOT/.build"

python3 - "$ROOT" <<'PY'
import base64
import hashlib
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

repo = Path(sys.argv[1])

with tempfile.TemporaryDirectory(prefix="tokenbar-package-test.", dir=repo / ".build") as temp:
    root = Path(temp)
    scripts = root / "Scripts"
    scripts.mkdir()
    for name in ("package_tokenbar.sh", "sparkle_signing_paths.sh"):
        shutil.copy2(repo / "Scripts" / name, scripts / name)
    # Best Dock Energy's icon, as Scripts/tokenbar_icon.sh leaves it.
    icon_source = root / "Resources/TokenBar/AppIcon/TokenBar.icns"
    icon_source.parent.mkdir(parents=True)
    icon_source.write_bytes(b"icns token bar icon")
    # The generated notices, which upstream's resources copy puts in the bundle.
    (root / "LICENSE").write_text("Test licence\n")
    notices_source = root / "Sources/CodexBar/Resources/TokenBar/THIRD_PARTY_NOTICES.txt"
    notices_source.parent.mkdir(parents=True)
    notices_source.write_text("Test notices\n")

    source = root / "input/CodexBar.app"
    contents = source / "Contents"
    resources = contents / "Resources"
    info_path = contents / "Info.plist"
    locale = resources / "en.lproj"
    version = contents / "Frameworks/Sparkle.framework/Versions/B"
    for relative in (
        "MacOS", "Helpers/CodexBar_CodexBarCore.bundle", "Resources/CodexBar_CodexBarCore.bundle",
        "Resources/KeyboardShortcuts_KeyboardShortcuts.bundle/Contents/Resources/en.lproj", "Resources/en.lproj",
        "PlugIns", "Resources/CodexBar_CodexBarTests.bundle/Contents/Resources/Fixtures",
        "Resources/CodexBar_CodexBarWidget.bundle/Contents/Resources/en.lproj",
        "Frameworks/Sparkle.framework/Versions/B/Updater.app/Contents/MacOS",
        "Frameworks/Sparkle.framework/Versions/B/XPCServices/Downloader.xpc/Contents/MacOS",
        "Frameworks/Sparkle.framework/Versions/B/XPCServices/Installer.xpc/Contents/MacOS",
    ):
        (contents / relative).mkdir(parents=True, exist_ok=True)
    (version.parent / "Current").symlink_to("B")
    executables = [
        contents / "MacOS/CodexBar",
        contents / "Helpers/CodexBarCLI",
        contents / "Helpers/CodexBarClaudeWatchdog",
        version / "Autoupdate",
        version / "Sparkle",
        version / "Updater.app/Contents/MacOS/Updater",
        version / "XPCServices/Downloader.xpc/Contents/MacOS/Downloader",
        version / "XPCServices/Installer.xpc/Contents/MacOS/Installer",
    ]
    for path in executables:
        path.write_text("test Mach-O marker")
        path.chmod(0o755)
    # A prebuilt pause helper outside the bundle, as SwiftPM would leave it.
    pause_helper = root / "input/TokenBarPauseHelper"
    pause_helper.write_text("test Mach-O marker")
    pause_helper.chmod(0o755)
    (resources / "TokenBar").mkdir()
    (resources / "TokenBar/THIRD_PARTY_NOTICES.txt").write_text("Test notices\n")
    # Upstream's icons, which packaging must replace.
    (resources / "Icon.icns").write_bytes(b"icns upstream icon")
    (resources / "Icon-classic.icns").write_bytes(b"icns upstream classic icon")
    nested = resources / "CodexBar_CodexBar.bundle/Contents/Resources"
    nested.mkdir(parents=True)
    (nested / "Icon-classic.icns").write_bytes(b"icns upstream classic icon")
    geometry = b"M17.0674 3.26367L17.0674"
    chatbox = notices_source.parent.parent / "ProviderIcon-chatbox.svg"
    shutil.copyfile(repo / "Sources/CodexBar/Resources" / chatbox.name, chatbox)
    assert geometry in chatbox.read_bytes()
    for folder in (resources, nested):
        shutil.copyfile(chatbox, folder / chatbox.name)
        (folder / "Brand-ProviderIcon-codex.png").write_bytes(b"codex png")
        (folder / "Brand-ProviderIcon-muse.svg").write_bytes(b"brand svg")
    # The official files the allowlist names, as upstream's resources copy and SwiftPM put them in the app.
    allowlist = "Sources/CodexBarCore/TokenBar/TokenBarOfficialLogo.swift"
    (root / allowlist).parent.mkdir(parents=True)
    shutil.copyfile(repo / allowlist, root / allowlist)
    official = {}
    for name in ("OAI_OpenAI-Blossom_Black.svg", "OAI_OpenAI-Blossom_White.svg", "Claude_Spark_Clay.svg"):
        official[name] = (repo / "Sources/CodexBar/Resources/TokenBar" / name).read_bytes()
        assert hashlib.sha256(official[name]).hexdigest() in (repo / allowlist).read_text(), name
        for folder in (resources / "TokenBar", nested):
            (folder / name).write_bytes(official[name])
    original_info = {
        "CFBundlePackageType": "APPL",
        "CFBundleExecutable": "CodexBar",
        "CFBundleIdentifier": "com.steipete.codexbar",
        "SUFeedURL": "https://example.invalid",
        "SUPublicEDKey": "c2FtcGxlIGtleQ==",
        "SUEnableAutomaticChecks": "yes",
        "SUAutomaticallyUpdate": True,
        # Upstream's exported pasteboard type: the description is renamed, the identifier is not.
        "UTExportedTypeDeclarations": [{
            "UTTypeIdentifier": "com.steipete.codexbar.menu-layout-item",
            "UTTypeDescription": "CodexBar menu bar layout token",
        }],
    }
    info_path.write_bytes(plistlib.dumps(original_info))
    # Values the rebrand must rename, beside technical names it must keep.
    renamed_strings = {
        "CodexBar key": ("CodexBar and CodexBarCLI", "Best Dock Energy and CodexBarCLI"),
        "open_ja": ("CodexBarを開く", "Best Dock Energyを開く"),
        "open_zh": ("打开CodexBar", "打开Best Dock Energy"),
        "ko": ("CodexBar가 사용량을 새로 고칩니다", "Best Dock Energy가 사용량을 새로 고칩니다"),
        "hyphen": ("Blocks CodexBar-owned Keychain access", "Blocks Best Dock Energy-owned Keychain access"),
        "de": ("Die CodexBar-Nutzung", "Die Best Dock Energy-Nutzung"),
        "sv": ("CodexBars lokala konfigurationsfil", "Best Dock Energys lokala konfigurationsfil"),
        "sentence": ("Turn CodexBar on. CodexBar's icon", "Turn Best Dock Energy on. Best Dock Energy's icon"),
        "technical": (
            "~/Library/Logs/CodexBar/ CodexBar.app CodexBar_CodexBarCore CodexBarStatus com.steipete.CodexBar",
            "~/Library/Logs/CodexBar/ CodexBar.app CodexBar_CodexBarCore CodexBarStatus com.steipete.CodexBar",
        ),
    }
    original_strings = "".join(f'"{key}" = "{value}";\n' for key, (value, _) in renamed_strings.items())
    strings = locale / "Localizable.strings"
    strings.write_text(original_strings)
    (locale / "Localizable.strings.bak").write_text("invalid plist; must be ignored")
    # Turkish suffixes after the new name take front vowels; English text in the Turkish table keeps "'s".
    turkish_strings = {
        "acc": ("CodexBar'ı aç. CodexBar’ı kapat.", "Best Dock Energy'yi aç. Best Dock Energy’yi kapat."),
        "gen": ("CodexBar'ın ayarları, CodexBar’ın simgesi", "Best Dock Energy'nin ayarları, Best Dock Energy’nin simgesi"),
        "cases": ("CodexBar'a, CodexBar'da, CodexBar'dan, CodexBar'de, CodexBar's",
                  "Best Dock Energy'ye, Best Dock Energy'de, Best Dock Energy'den, Best Dock Energy'de, Best Dock Energy's"),
    }
    (resources / "tr.lproj").mkdir()
    (resources / "tr.lproj/Localizable.strings").write_text(
        "".join(f'"{key}" = "{value}";\n' for key, (value, _) in turkish_strings.items()))
    dictionary = {
        "CodexBar key": {
            "NSStringLocalizedFormatKey": "%#@events@ in CodexBar",
            "events": {
                "NSStringFormatSpecTypeKey": "NSStringPluralRuleType",
                "NSStringFormatValueTypeKey": "d",
                "other": "%d events in CodexBar",
            },
        },
    }
    (locale / "Localizable.stringsdict").write_bytes(plistlib.dumps(dictionary))
    keyboard = "KeyboardShortcuts_KeyboardShortcuts.bundle/Contents/Resources/en.lproj/Localizable.strings"
    (resources / keyboard).write_text(original_strings)
    outside = root / "outside"
    outside.mkdir()
    (outside / "Localizable.strings").write_text(original_strings)
    (resources / "linked.lproj").symlink_to(outside)
    (resources / "fr.lproj").mkdir()
    (resources / "fr.lproj/Localizable.strings").symlink_to("../en.lproj/Localizable.strings")

    # Certificates for the stubbed `security find-certificate`. Each leaf is issued by a CA whose subject also
    # has a 10-character OU, so reading the issuer's OU instead of the subject's would fail the test.
    certs = root / "certs"
    certs.mkdir()

    def openssl(*arguments):
        subprocess.run(["openssl", *arguments], check=True, capture_output=True)

    openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-keyout", str(certs / "ca.key"),
            "-out", str(certs / "ca.pem"),
            "-subj", "/CN=Test Developer Relations CA/OU=G3ISSUER01/O=Test Authority/C=US")

    def leaf(name, subject):
        openssl("req", "-newkey", "rsa:2048", "-nodes", "-keyout", str(certs / f"{name}.key"),
                "-out", str(certs / f"{name}.csr"), "-subj", subject)
        openssl("x509", "-req", "-in", str(certs / f"{name}.csr"), "-CA", str(certs / "ca.pem"),
                "-CAkey", str(certs / "ca.key"), "-CAcreateserial", "-days", "2", "-out", str(certs / f"{name}.pem"))
        return (certs / f"{name}.pem").read_text()

    apple_development = "Apple Development: Test Person (PERS0NAL01)"
    developer_id = "Developer ID Application: Test Org (TEAMABCDE1)"
    no_team = "Apple Development: No Team (N0TEAM0001)"
    missing_cert = "Apple Development: Missing (M1SSING001)"
    certificates = {
        "C" * 40: (apple_development, leaf("development", "/UID=PERS0NAL01/CN=" + apple_development
                                         + "/OU=TEAMABCDE1/O=Test Person/C=US")),
        "D" * 40: (developer_id, leaf("developer-id", "/UID=TEAMABCDE1/CN=" + developer_id
                                    + "/OU=TEAMABCDE1/O=Test Org/C=US")),
        "E" * 40: (no_team, leaf("no-team", "/CN=" + no_team + "/O=No Team/C=US")),
    }
    (root / "certificates.json").write_text(json.dumps(certificates))

    # Keep signature and identity operations entirely synthetic. Real plist
    # parsing, bundle copying, staging, and publication run against the fixture.
    mock_bin = root / "bin"
    mock_bin.mkdir()
    mock = mock_bin / "mock-tool"
    mock.write_text(r"""#!/usr/bin/env python3
import json
import os
import plistlib
import sys
import zipfile
from pathlib import Path

tool = Path(sys.argv[0]).name
args = sys.argv[1:]
if os.environ.get("MOCK_LOG"):
    with open(os.environ["MOCK_LOG"], "a") as log:
        log.write(" ".join([tool, *args]) + "\n")
target = Path(args[-1])
failure = os.environ.get("MOCK_FAILURE", "")
fingerprint = "A" * 40
state_path = Path(os.environ["MOCK_STATE"])
state = json.loads(state_path.read_text()) if state_path.exists() else {}
certificates = json.loads(Path(os.environ["MOCK_CERTIFICATES"]).read_text())
if tool == "security":
    if args[0] == "find-identity":
        # Listing names only; never the private-key validity check.
        assert args == ["find-identity", "-p", "codesigning"], args
        if failure == "expired":
            print(f'  1) {fingerprint} "Token Bar Dev" (CSSMERR_TP_CERT_EXPIRED)')
        else:
            print(f'  1) {fingerprint} "Token Bar Dev" (CSSMERR_TP_NOT_TRUSTED)')
        if failure == "ambiguous":
            print('  2) ' + "B" * 40 + ' "Token Bar Dev"')
        for index, (hash, (name, _)) in enumerate(certificates.items(), start=3):
            print(f'  {index}) {hash} "{name}"')
        print('  5) ' + "F" * 40 + ' "Apple Development: Missing (M1SSING001)"')
        print('  Valid identities only')
    else:
        assert args[:3] == ["find-certificate", "-a", "-c"] and args[4:] == ["-Z", "-p"], args
        # Like the real tool, -c matches a substring, so every Apple Development certificate is printed.
        for hash, (name, pem) in certificates.items():
            if args[3].split(":")[0] in name:
                print("SHA-256 hash: " + "0" * 64)
                print(f"SHA-1 hash: {hash}")
                print(pem, end="")
elif tool == "xcrun" and args[:2] == ["notarytool", "submit"]:
    archive = Path(args[2])
    assert args[3:] == ["--keychain-profile", "test-profile", "--wait", "--output-format", "json"], args
    if archive.suffix == ".zip":
        assert "Best Dock Energy.app/Contents/Info.plist" in zipfile.ZipFile(archive).namelist()
    else:
        assert archive.suffix == ".dmg" and archive.is_file(), args
    kind = archive.suffix[1:]
    if failure == "notary-error":
        sys.exit("Error: HTTP status code: 401. Unable to authenticate.")
    # Like the real tool, a rejected submission still exits 0.
    rejected = failure in (f"invalid-{kind}", f"invalid-{kind}-no-log")
    print(json.dumps({"id": f"0000-{kind}", "status": "Invalid" if rejected else "Accepted",
                      "message": "Processing complete"}))
    if failure == "notary-exit":
        sys.exit(1)
elif tool == "xcrun" and args[:2] == ["notarytool", "log"]:
    assert args[2].startswith("0000-") and args[3:] == ["--keychain-profile", "test-profile"], args
    if failure.endswith("-no-log"):
        sys.exit("mock log not ready")
    print('{"issues": [{"message": "The signature does not include a secure timestamp."}]}')
elif tool == "xcrun" and args[:2] in (["stapler", "staple"], ["stapler", "validate"]):
    kind = "dmg" if target.suffix == ".dmg" else "app"
    if failure == f"{args[1]}-{kind}":
        sys.exit(f"mock stapler {args[1]} failure")
    if args[1] == "validate":
        assert b"ticket" in (target if kind == "dmg" else target / "Contents/CodeResources").read_bytes()
    elif kind == "dmg":
        target.write_bytes(target.read_bytes() + b"\nticket")
    else:
        (target / "Contents/CodeResources").write_text("ticket")
elif tool == "spctl":
    kind = "dmg" if target.suffix == ".dmg" else "app"
    options = ["-t", "open", "--context", "context:primary-signature"] if kind == "dmg" else ["-t", "exec"]
    assert args == ["-a", *options, "-vv", str(target)], args
    if failure == f"rejected-{kind}":
        print(f"{target}: rejected\nsource=Unnotarized Developer ID", file=sys.stderr)
        sys.exit(3)
    source = "Developer ID" if failure == f"source-{kind}" else "Notarized Developer ID"
    print(f"{target}: accepted\nsource={source}", file=sys.stderr)
elif tool == "hdiutil":
    folder = Path(args[4])
    assert (folder / "LICENSE.txt").read_text() == "Test licence\n"
    assert (folder / "THIRD_PARTY_NOTICES.txt").read_text() == "Test notices\n"
    assert args[:-1] == ["create", "-volname", "Best Dock Energy", "-srcfolder", str(folder),
                         "-fs", "HFS+", "-format", "UDZO"], args
    if failure == "hdiutil":
        sys.exit("mock hdiutil failure")
    target.write_text(json.dumps({
        "entries": {entry.name: os.readlink(entry) if entry.is_symlink() else "bundle" for entry in folder.iterdir()},
        "stapled": (folder / "Best Dock Energy.app/Contents/CodeResources").is_file(),
    }))
elif tool == "otool":
    content = target.read_bytes()
    if content == b"test Mach-O marker" or content.startswith(bytes.fromhex("cffaedfe")):
        dylib = target.name == "Sparkle" or target.suffix == ".dylib"
        print("MH_MAGIC_64 ARM64 ALL 0x00", "DYLIB" if dylib else "EXECUTE")
elif "--force" in args:
    assert args[args.index("--sign") + 1] == os.environ["MOCK_EXPECTED_ID"], args
    assert "--deep" not in args, args
    state[str(target)] = {
        "runtime": args[args.index("--options") + 1] == "runtime" if "--options" in args else False,
        "timestamp": "--timestamp" in args,
    }
    state_path.write_text(json.dumps(state))
    if "--entitlements" in args:
        shutil_path = Path(args[args.index("--entitlements") + 1])
        (target.parent / "mock-entitlements").write_bytes(shutil_path.read_bytes())
        state_path.with_name("last-entitlements.plist").write_bytes(shutil_path.read_bytes())
        if failure == "sign":
            sys.exit("mock signing failure")
elif "--verify" in args:
    if "-R" in args:
        assert args[args.index("-R") + 1].startswith('=identifier "')
    elif "--verbose=1" in args:
        if failure == "verify":
            sys.exit("mock signature verification failure")
        if failure == "leftover":
            (target / "Contents/Resources/CodexBar_CodexBarTests.bundle").mkdir()
        if failure == "notices":
            (target / "Contents/Resources/TokenBar/THIRD_PARTY_NOTICES.txt").write_text("stale")
        if failure == "type-description":
            path = target / "Contents/Info.plist"
            info = plistlib.loads(path.read_bytes())
            info["UTExportedTypeDeclarations"][0]["UTTypeDescription"] = "CodexBar menu bar layout token"
            path.write_bytes(plistlib.dumps(info))
        if failure == "icon":
            (target / "Contents/Resources/Icon-classic.icns").write_bytes(b"icns upstream classic icon")
        if failure.startswith("plist:"):
            key = failure.removeprefix("plist:")
            path = target / "Contents/Info.plist"
            info = plistlib.loads(path.read_bytes())
            info[key] = 0 if key.startswith("SU") else "unexpected"
            path.write_bytes(plistlib.dumps(info))
    elif failure == "source-seal":
        sys.exit("mock input signature verification failure")
elif any(a.startswith("-dv") for a in args):
    verbose = "-dvv" in args
    team = os.environ.get("MOCK_TEAM", "not set")
    if failure == "team" and target.suffix == ".app":
        team = "OTHERTEAM0"
    if failure == "helper-team" and target.name == "TokenBarPauseHelper":
        team = "OTHERTEAM0"
    signed = state.get(str(target), {})
    runtime = signed.get("runtime") and not (failure == "no-runtime" and target.name == "CodexBarClaudeWatchdog")
    flags = "0x10000(runtime)" if runtime else "0x0(none)"
    print(f"CodeDirectory v=20500 size=100 flags={flags} hashes=1+7 location=embedded", file=sys.stderr)
    # Like the real codesign, the Timestamp= line only appears at verbosity 2 (-dvv).
    if verbose and signed.get("timestamp") and failure != "no-timestamp":
        print("Timestamp=Dec 3, 2026 at 09:00:00", file=sys.stderr)
    print(f"TeamIdentifier={team}", file=sys.stderr)
elif "--entitlements" in args:
    data = (target.parent / "mock-entitlements").read_bytes()
    sys.stdout.buffer.write(plistlib.dumps({}) if failure == "entitlements" else data)
else:
    sys.exit(f"Unexpected {tool} invocation: {args}")
""")
    mock.chmod(0o755)
    for name in ("codesign", "security", "otool", "xcrun", "spctl", "hdiutil"):
        (mock_bin / name).symlink_to(mock.name)

    environment = {key: value for key, value in os.environ.items()
                   if not key.startswith(("TOKENBAR_", "MOCK_", "GIT_"))}
    # The fixture is its own checkout, for the default build number; the user's git settings stay out of it.
    environment.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
    environment.update(PATH=f"{mock_bin}{os.pathsep}{os.environ['PATH']}", TOKENBAR_SKIP_BUILD="1",
                       TOKENBAR_INPUT_APP=str(source), TOKENBAR_PAUSE_HELPER=str(pause_helper),
                       MOCK_EXPECTED_ID="A" * 40, MOCK_STATE=str(root / "mock-state.json"),
                       MOCK_CERTIFICATES=str(root / "certificates.json"))
    output = root / "Best Dock Energy.app"
    dist = root / "dist"

    def git(*arguments):
        return subprocess.run(["git", "-C", str(root), "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                               *arguments], env=environment, check=True, capture_output=True, text=True).stdout.strip()

    git("init", "--quiet")
    for number in range(3):
        git("commit", "--quiet", "--allow-empty", "-m", f"commit {number}")

    def run(expected, *arguments, **overrides):
        result = subprocess.run([str(scripts / "package_tokenbar.sh"), *arguments],
                                env=dict(environment, **overrides), capture_output=True, text=True)
        if expected is None:
            assert result.returncode == 0, result.stdout + result.stderr
        else:
            assert result.returncode != 0 and expected in result.stderr, result.stdout + result.stderr
        assert not list(root.glob(".build/tokenbar-package.*")), "Stage left behind"
        (root / "mock-state.json").unlink(missing_ok=True)
        return result.stdout + result.stderr

    output.mkdir()
    marker = output / "last-good"
    marker.write_text("last good package")
    output_inode = output.stat().st_ino

    def verify_previous_output():
        assert output.stat().st_ino == output_inode and marker.read_text() == "last good package"
        assert info_path.read_bytes() == plistlib.dumps(original_info)
        assert strings.read_text() == original_strings
        assert (outside / "Localizable.strings").read_text() == original_strings

    for key, invalid in (
        ("TOKENBAR_BUNDLE_ID", "dev..bar"), ("TOKENBAR_BUNDLE_ID", 'dev.bar"'),
        ("TOKENBAR_BUNDLE_ID", ""), ("TOKENBAR_BUNDLE_ID", "-.-"), ("TOKENBAR_BUNDLE_ID", "dev.1bar"),
        ("TOKENBAR_BUNDLE_ID", "com.steipete.codexbar"), ("TOKENBAR_BUNDLE_ID", "COM.Steipete.CodexBar.child"),
        ("TOKENBAR_BUNDLE_ID", "com.steipete"), ("TOKENBAR_SKIP_BUILD", "yes"), ("TOKENBAR_SKIP_BUILD", "true"),
        ("TOKENBAR_GROUP_PREFIX", "short"),
        ("TOKENBAR_GROUP_PREFIX", "TOKENBAR<1"), ("TOKENBAR_VERSION", "1.2-beta"),
        ("TOKENBAR_VERSION", "1.2.3.4"), ("TOKENBAR_BUILD", "1\n2"), ("TOKENBAR_BUILD", ""),
        ("TOKENBAR_DMG", "yes"),
    ):
        run(f"Invalid {key}", **{key: invalid})
        verify_previous_output()
    run("Invalid configuration 'bogus'", "bogus")
    run("Expected at most one argument", "release", "extra")
    verify_previous_output()
    run("Ambiguous code-signing identity", MOCK_FAILURE="ambiguous")
    run("cannot sign: CSSMERR_TP_CERT_EXPIRED", MOCK_FAILURE="expired")
    run("Code-signing identity not found", TOKENBAR_IDENTITY="Token Bar")
    run("mock input signature verification failure", MOCK_FAILURE="source-seal")
    verify_previous_output()

    executables[2].unlink()
    run("Expected a Mach-O EXECUTE")
    executables[2].write_text("not a Mach-O")
    executables[2].chmod(0o755)
    run("Expected a Mach-O EXECUTE")
    executables[2].write_text("test Mach-O marker")
    run("Expected a built TokenBarPauseHelper", TOKENBAR_PAUSE_HELPER=str(root / "missing-helper"))
    pause_helper.write_text("not a Mach-O")
    run("Expected a Mach-O EXECUTE")
    pause_helper.write_text("test Mach-O marker")
    verify_previous_output()
    cli = contents / "Helpers/CodexBarCLI"
    original_cli = cli.read_bytes()
    cli.write_bytes(bytes.fromhex("cffaedfe") + base64.b64encode(chatbox.read_bytes()))
    run("Embedded provider artwork")
    cli.write_bytes(original_cli)
    (nested / "renamed.dat").write_bytes(geometry)
    run("Chatbox artwork remains")
    (nested / "renamed.dat").unlink()
    verify_previous_output()
    # Only the allowlisted official files, unaltered, may remain: any other logo fails the package.
    black = nested / "OAI_OpenAI-Blossom_Black.svg"
    black.write_bytes(official[black.name].replace(b'fill="black"', b'fill="#10a37f"'))
    run("Altered official logo")
    black.unlink()
    # The loose copy upstream's resources copy leaves is not the one the app reads.
    run("Official logo missing from CodexBar_CodexBar.bundle: OAI_OpenAI-Blossom_Black.svg")
    black.write_bytes(official[black.name])
    clay = nested / "Claude_Spark_Clay.svg"
    clay.write_bytes(official[clay.name].replace(b"#D97757", b"#000000"))
    run("Altered official logo")
    clay.write_bytes(official[clay.name])
    for stray, data in (("Claude-spark.svg", b"<svg/>"), ("renamed.svg", b"<svg/>"),
                        ("Claude Spark - Clay.svg", official[clay.name]), ("Claude_Spark_Clay.png", b"png"),
                        ("OAI_OpenAI-Blossom_Black.png", b"png"), ("anthropic-logo.pdf", b"pdf")):
        (nested / stray).write_bytes(data)
        assert stray in run("Logo not on the allowlist"), stray
        (nested / stray).unlink()
    verify_previous_output()
    strings.write_bytes(plistlib.dumps({"key": 1}))
    run("Invalid localization table")
    strings.write_text(original_strings)
    verify_previous_output()

    for key in (
        "CFBundleIdentifier", "CFBundleShortVersionString", "CFBundleVersion", "CodexBarDefaultsDomain",
        "NSCalendarsFullAccessUsageDescription", "NSAppleEventsUsageDescription", "CFBundleIconFile",
        "SUEnableAutomaticChecks", "SUAutomaticallyUpdate", "SUFeedURL", "SUPublicEDKey", "TokenBarFeatures",
        "NSHumanReadableCopyright",
    ):
        run(key, MOCK_FAILURE=f"plist:{key}")
        verify_previous_output()
    for failure, expected in (
        ("sign", "mock signing failure"), ("verify", "mock signature verification failure"),
        ("team", "App signature team differs"), ("entitlements", "Signed entitlements disagree"),
        ("helper-team", "Pause helper signature team differs"),
        ("leftover", "Test or widget resources are still in the staged app"),
        ("icon", "Contents/Resources/Icon-classic.icns is not Best Dock Energy's icon"),
        ("notices", "THIRD_PARTY_NOTICES.txt is missing or out of date"),
        ("type-description", "An exported type is still described with upstream's name"),
    ):
        run(expected, MOCK_FAILURE=failure)
        verify_previous_output()

    # The icon must exist before any work starts.
    icon_source.rename(root / "icon-aside")
    run("Missing Best Dock Energy's icon")
    (root / "icon-aside").rename(icon_source)
    notices_source.rename(root / "notices-aside")
    run("Missing the notices")
    (root / "notices-aside").rename(notices_source)
    # A nested bundle the script cannot order is refused rather than sealed unsigned.
    (contents / "Frameworks/Other.framework").mkdir()
    run("Unexpected nested bundle Contents/Frameworks/Other.framework")
    (contents / "Frameworks/Other.framework").rmdir()
    verify_previous_output()

    # Team ID: from the certificate's subject OU (never the issuer's, never the personal ID in the name), or from
    # TOKENBAR_TEAM_ID, and they must agree.
    development = dict(TOKENBAR_IDENTITY=apple_development, MOCK_EXPECTED_ID="C" * 40, MOCK_TEAM="TEAMABCDE1")
    for key, invalid in (("TOKENBAR_TEAM_ID", "teamabcde1"), ("TOKENBAR_TEAM_ID", "SHORT"),
                         ("TOKENBAR_TIMESTAMP", "yes"), ("TOKENBAR_NOTARIZE", "true")):
        run(f"Invalid {key}", **{key: invalid})
    run("TOKENBAR_TEAM_ID is OTHERTEAM1, but the code-signing certificate's Team ID is TEAMABCDE1",
        TOKENBAR_TEAM_ID="OTHERTEAM1", **development)
    run("TOKENBAR_TEAM_ID is TEAMABCDE1, but the identity has no Team ID", TOKENBAR_TEAM_ID="TEAMABCDE1")
    run("TOKENBAR_TEAM_ID is TEAMABCDE1, but the identity has no Team ID", TOKENBAR_TEAM_ID="TEAMABCDE1",
        TOKENBAR_IDENTITY="-", MOCK_EXPECTED_ID="-")
    run("names no Team ID; set TOKENBAR_TEAM_ID", TOKENBAR_IDENTITY=no_team, MOCK_EXPECTED_ID="E" * 40)
    run("certificate was not found", TOKENBAR_IDENTITY=missing_cert, MOCK_EXPECTED_ID="F" * 40)
    # What codesign records must be the team the certificate named.
    run("The signature's Team ID (none) differs from the identity's (TEAMABCDE1)",
        **dict(development, MOCK_TEAM="not set"))
    run("The signature's Team ID (SIGNTEAM01) differs from the identity's (none)", MOCK_TEAM="SIGNTEAM01")
    run("Missing the Hardened Runtime on Contents/Helpers/CodexBarClaudeWatchdog",
        MOCK_FAILURE="no-runtime", **development)
    run("The app signature has no secure timestamp", MOCK_FAILURE="no-timestamp", **development)
    # Notarization is Developer ID only, needs the timestamp and a notarytool profile, and is checked first.
    run("TOKENBAR_NOTARIZE=1 needs a Developer ID Application identity", TOKENBAR_NOTARIZE="1", **development)
    run("TOKENBAR_NOTARIZE=1 needs a Developer ID Application identity", TOKENBAR_NOTARIZE="1")
    developer = dict(TOKENBAR_IDENTITY=developer_id, MOCK_EXPECTED_ID="D" * 40, MOCK_TEAM="TEAMABCDE1")
    run("TOKENBAR_NOTARIZE=1 needs a secure timestamp", TOKENBAR_NOTARIZE="1", TOKENBAR_TIMESTAMP="0", **developer)
    run("TOKENBAR_NOTARIZE=1 needs TOKENBAR_NOTARY_PROFILE", TOKENBAR_NOTARIZE="1", **developer)
    run("TOKENBAR_DMG=1 needs TOKENBAR_NOTARIZE=1", TOKENBAR_DMG="1", **developer)
    verify_previous_output()

    notarized = dict(developer, TOKENBAR_NOTARIZE="1", TOKENBAR_NOTARY_PROFILE="test-profile")
    tool_log = root / "tools.log"

    def notary_calls():
        calls = tool_log.read_text().splitlines()
        tool_log.unlink()
        return [line for line in calls if line.split()[0] in ("xcrun", "spctl", "hdiutil")
                or line.startswith("codesign") and line.endswith(".dmg")]

    dist.write_text("not a directory")
    run("Expected a real directory for the downloads", **notarized)
    dist.unlink()
    dist.mkdir()
    earlier_download = dist / "BestDockEnergy-1.0.0.zip"
    earlier_download.write_text("earlier download")

    def verify_previous_downloads():
        assert [path.name for path in dist.iterdir()] == [earlier_download.name]
        assert earlier_download.read_text() == "earlier download"

    # A rejected submission fetches and prints Apple's log, and nothing is stapled or published.
    log = run("Notarization of BestDockEnergy-1.0.0-upload.zip failed (status: Invalid)",
              MOCK_FAILURE="invalid-zip", MOCK_LOG=str(tool_log), **notarized)
    assert "Notarization log for submission 0000-zip:" in log
    assert "The signature does not include a secure timestamp." in log
    calls = notary_calls()
    assert [line.split()[1:3] for line in calls] == [["notarytool", "submit"], ["notarytool", "log"]], calls
    assert calls[1] == "xcrun notarytool log 0000-zip --keychain-profile test-profile"
    log = run("failed (status: Invalid)", MOCK_FAILURE="invalid-zip-no-log", **notarized)
    assert "Unable to fetch the log; try: xcrun notarytool log 0000-zip --keychain-profile test-profile" in log
    # No submission to ask about: the tool's own error is what there is to show.
    log = run("failed (status: unknown)", MOCK_FAILURE="notary-error", MOCK_LOG=str(tool_log), **notarized)
    assert "Unable to authenticate" in log and len(notary_calls()) == 1
    for failure, expected in (
        ("notary-exit", "failed (status: Accepted)"),
        ("staple-app", "Unable to staple the notarization ticket to Best Dock Energy.app"),
        ("validate-app", "The stapled ticket on Best Dock Energy.app does not validate"),
        ("rejected-app", "Gatekeeper rejects Best Dock Energy.app"),
        ("source-app", "does not report Best Dock Energy.app as accepted, source=Notarized Developer ID"),
        ("hdiutil", "Unable to create the disk image"),
        ("invalid-dmg", "Notarization of BestDockEnergy-1.0.0.dmg failed (status: Invalid)"),
        ("staple-dmg", "Unable to staple the notarization ticket to BestDockEnergy-1.0.0.dmg"),
        ("validate-dmg", "The stapled ticket on BestDockEnergy-1.0.0.dmg does not validate"),
        ("rejected-dmg", "Gatekeeper rejects BestDockEnergy-1.0.0.dmg"),
        ("source-dmg", "does not report BestDockEnergy-1.0.0.dmg as accepted"),
    ):
        run(expected, MOCK_FAILURE=failure, TOKENBAR_DMG="1", **notarized)
        verify_previous_output()
        verify_previous_downloads()

    # Loose nested code a future build might add, signed before what contains it.
    extras = [contents / "Helpers/extra-tool", contents / "Frameworks/libextra.dylib"]
    for path in extras:
        path.write_bytes(bytes.fromhex("cffaedfe") + b" extra code")
        path.chmod(0o755)
    sparkle_order = [
        "Versions/B/Autoupdate", "Versions/B/Updater.app/Contents/MacOS/Updater", "Versions/B/Updater.app",
        "Versions/B/XPCServices/Downloader.xpc/Contents/MacOS/Downloader", "Versions/B/XPCServices/Downloader.xpc",
        "Versions/B/XPCServices/Installer.xpc/Contents/MacOS/Installer", "Versions/B/XPCServices/Installer.xpc",
        "Versions/B/Sparkle", "Versions/B", "Sparkle.framework",
    ]
    helper_order = ["Contents/Helpers/CodexBarCLI", "Contents/Helpers/CodexBar_CodexBarCore.bundle",
                    "Contents/Helpers/CodexBarClaudeWatchdog", "Contents/Helpers/TokenBarPauseHelper", "Best Dock Energy.app"]
    local_note = ("Note: local build; not for public distribution; Gatekeeper on other Macs will block it until it is "
                  "signed with Developer ID and notarized.")

    def signing_calls():
        calls = tool_log.read_text().splitlines()
        tool_log.unlink()
        return calls, [line for line in calls if line.startswith("codesign --force")]

    # Paths contain spaces, so each line is matched by its end rather than split into arguments.
    def assert_signing_order(signs):
        assert sorted(Path(line).name for line in signs[:2]) == ["extra-tool", "libextra.dylib"], signs
        assert len(signs) == 2 + len(sparkle_order) + len(helper_order), signs
        for line, suffix in zip(signs[2:], sparkle_order + helper_order):
            assert line.endswith("/" + suffix), (line, suffix)

    def assert_icons():
        assert not list(output.rglob("ProviderIcon-*.svg"))
        assert not list(output.rglob("Brand-ProviderIcon-*"))
        kept = {path.relative_to(output).as_posix(): path.read_bytes() for path in output.rglob("*")
                if path.suffix.lower() == ".svg"}
        assert sorted(kept) == sorted(f"{folder}/{name}" for name in official for folder in (
            "Contents/Resources/TokenBar", nested.relative_to(source).as_posix())), sorted(kept)
        for path, data in kept.items():
            assert data == official[path.rsplit("/", 1)[1]], path
        for path in output.rglob("*"):
            if path.is_file() and not path.is_symlink():
                assert geometry not in path.read_bytes(), path
                assert base64.b64encode(chatbox.read_bytes()) not in path.read_bytes(), path
        assert (output / nested.relative_to(source) / "Icon-classic.icns").read_bytes() == icon_source.read_bytes()
        for icon in ("Icon.icns", "Icon-classic.icns"):
            assert (output / "Contents/Resources" / icon).read_bytes() == icon_source.read_bytes()

    # Apple Development: the Hardened Runtime on everything, a secure timestamp, the hardened entitlements.
    log = run(None, "debug", TOKENBAR_IDENTITY="c" * 40, MOCK_EXPECTED_ID="C" * 40, MOCK_TEAM="TEAMABCDE1",
              MOCK_FAILURE="ambiguous", TOKENBAR_BUNDLE_ID="dev.tokenbar.debugVariant", TOKENBAR_VERSION="2.3.4",
              TOKENBAR_BUILD="16", TOKENBAR_GROUP_PREFIX="FALLBACK01", MOCK_LOG=str(tool_log))
    assert "Signing for team TEAMABCDE1 with the Hardened Runtime and a secure timestamp." in log
    assert log.count(local_note) == 2, log
    assert "Verified the Hardened Runtime on 11 pieces of code, and the secure timestamp." in log, log
    assert "Verified signed app group: TEAMABCDE1.com.steipete.codexbar.debug" in log
    assert ("Verified signed entitlements: com.apple.security.automation.apple-events, "
            "com.apple.security.personal-information.calendars") in log
    assert "Verified Best Dock Energy's icon in Icon.icns and Icon-classic.icns" in log
    assert "embedded pause helper (dev.tokenbar.debugVariant.pause-helper)" in log
    assert plistlib.loads((root / "last-entitlements.plist").read_bytes()) == {
        "com.apple.security.application-groups": ["TEAMABCDE1.com.steipete.codexbar.debug"],
        "com.apple.security.automation.apple-events": True,
        "com.apple.security.personal-information.calendars": True,
    }
    calls, signs = signing_calls()
    assert_signing_order(signs)
    for line in signs:
        assert " --force --options runtime --timestamp --sign " + "C" * 40 + " " in " " + line, line
        assert "--deep" not in line and ("--entitlements" in line) == line.endswith("/Best Dock Energy.app"), line
    # Only the public certificate is read: no private-key validity check, no other Keychain call.
    keychain = [line for line in calls if line.startswith("security ")]
    assert keychain == ["security find-identity -p codesigning",
                        f"security find-certificate -a -c {apple_development} -Z -p"], keychain
    embedded = output / "Contents/Helpers/TokenBarPauseHelper"
    assert embedded.read_text() == "test Mach-O marker" and not embedded.is_symlink()
    assert embedded.stat().st_mode & 0o777 == 0o755
    assert pause_helper.read_text() == "test Mach-O marker"
    helper_sign = [line for line in signs if "--identifier dev.tokenbar.debugVariant.pause-helper" in line]
    assert len(helper_sign) == 1 and helper_sign[0].endswith("/Contents/Helpers/TokenBarPauseHelper"), signs
    assert any(line.startswith("codesign --verify --strict -R =identifier \"dev.tokenbar.debugVariant.pause-helper\" "
                               "and certificate leaf = H\"" + "C" * 40 + "\"") for line in calls), calls
    assert not marker.exists()
    assert_icons()
    info = plistlib.loads((output / "Contents/Info.plist").read_bytes())
    assert info["CFBundleIdentifier"] == info["CodexBarDefaultsDomain"] == "dev.tokenbar.debugVariant"
    assert info["CodexBarTeamID"] == "TEAMABCDE1" and info["CFBundleIconFile"] == "Icon"
    assert info["CFBundleShortVersionString"] == "2.3.4" and info["CFBundleVersion"] == "16"
    assert info["NSCalendarsFullAccessUsageDescription"] == "Best Dock Energy shows your next calendar event beside the Dock."
    assert info["NSAppleEventsUsageDescription"] == "Best Dock Energy opens your terminal app to run the command you chose."
    assert "SUFeedURL" not in info and "SUPublicEDKey" not in info
    assert info["SUEnableAutomaticChecks"] is info["SUAutomaticallyUpdate"] is False
    assert info["TokenBarFeatures"] is True
    assert info["NSHumanReadableCopyright"] == (
        "Best Dock Energy changes © 2026 the Best Dock Energy contributors. Based on CodexBar © 2026 Peter Steinberger. "
        "MIT License.")
    assert info["UTExportedTypeDeclarations"] == [{
        "UTTypeIdentifier": "com.steipete.codexbar.menu-layout-item",
        "UTTypeDescription": "Best Dock Energy menu bar layout token",
    }]
    assert (output / "Contents/Resources/TokenBar/THIRD_PARTY_NOTICES.txt").read_text() == "Test notices\n"
    new_resources = output / "Contents/Resources"
    new_locale = new_resources / "en.lproj"
    assert plistlib.loads((new_locale / strings.name).read_bytes()) == {
        key: renamed for key, (_, renamed) in renamed_strings.items()
    }
    assert plistlib.loads((new_resources / "tr.lproj/Localizable.strings").read_bytes()) == {
        key: renamed for key, (_, renamed) in turkish_strings.items()
    }
    entry = plistlib.loads((new_locale / "Localizable.stringsdict").read_bytes())["CodexBar key"]
    assert entry["NSStringLocalizedFormatKey"] == "%#@events@ in Best Dock Energy"
    assert entry["events"]["other"] == "%d events in Best Dock Energy"
    assert (new_locale / "Localizable.strings.bak").read_text() == "invalid plist; must be ignored"
    assert (new_resources / keyboard).read_text() == original_strings
    assert (new_resources / "linked.lproj").is_symlink()
    assert (new_resources / "fr.lproj/Localizable.strings").is_symlink()
    assert (outside / "Localizable.strings").read_text() == original_strings
    assert not (output / "Contents/PlugIns").exists()
    assert not (new_resources / "CodexBar_CodexBarTests.bundle").exists()
    assert not (new_resources / "CodexBar_CodexBarWidget.bundle").exists()
    assert info_path.read_bytes() == plistlib.dumps(original_info)
    assert strings.read_text() == original_strings
    assert (resources / "Icon.icns").read_bytes() == b"icns upstream icon"

    # Developer ID with TOKENBAR_TIMESTAMP=0 and the Team ID given explicitly: still hardened, no timestamp, no
    # local-build note, but a reminder that it is not notarized.
    log = run(None, TOKENBAR_TIMESTAMP="0", TOKENBAR_TEAM_ID="TEAMABCDE1", MOCK_LOG=str(tool_log), **developer)
    assert "without a secure timestamp (TOKENBAR_TIMESTAMP=0)" in log
    assert "Verified the Hardened Runtime on 11 pieces of code (no timestamp requested)." in log
    assert local_note not in log and "Developer ID signature, not notarized" in log
    assert "Verified signed app group: TEAMABCDE1.com.steipete.codexbar" in log
    _, signs = signing_calls()
    assert_signing_order(signs)
    for line in signs:
        assert " --force --options runtime --timestamp=none --sign " + "D" * 40 + " " in " " + line, line

    # No Team ID (the self-signed Token Bar Dev): the old behaviour, without the Hardened Runtime.
    log = run(None, MOCK_LOG=str(tool_log))
    assert "Signing without a Team ID: no Hardened Runtime." in log and log.count(local_note) == 2
    assert "Verified signed app group: TOKENBAR01.com.steipete.codexbar" in log
    assert "Verified signed entitlements" not in log and "Hardened Runtime on" not in log
    assert plistlib.loads((root / "last-entitlements.plist").read_bytes()) == {
        "com.apple.security.application-groups": ["TOKENBAR01.com.steipete.codexbar"],
    }
    calls, signs = signing_calls()
    assert_signing_order(signs)
    for line in signs:
        assert " --force --timestamp=none --sign " + "A" * 40 + " " in " " + line and "--options" not in line, line
    assert [line for line in calls if line.startswith("security ")] == ["security find-identity -p codesigning"]
    assert plistlib.loads((output / "Contents/Info.plist").read_bytes())["CodexBarTeamID"] == "TOKENBAR01"
    assert_icons()
    for path in extras:
        path.unlink()

    shutil.rmtree(output)
    # Missing updater keys are added as booleans and an absent feed stays absent.
    for key in ("SUFeedURL", "SUEnableAutomaticChecks", "SUAutomaticallyUpdate"):
        original_info.pop(key)
    info_path.write_bytes(plistlib.dumps(original_info))
    log = run(None, TOKENBAR_IDENTITY="-", MOCK_EXPECTED_ID="-")
    assert "Verified signed app group: TOKENBAR01.com.steipete.codexbar" in log and local_note in log
    info = plistlib.loads((output / "Contents/Info.plist").read_bytes())
    assert "SUFeedURL" not in info
    assert info["SUEnableAutomaticChecks"] is info["SUAutomaticallyUpdate"] is False
    assert_icons()

    # Version defaults: 1.0.0, numbered by the commits at HEAD, so a later commit gives a higher build.
    def version_of(**overrides):
        log = run(None, **overrides)
        info = plistlib.loads((output / "Contents/Info.plist").read_bytes())
        shown = info["CFBundleShortVersionString"], info["CFBundleVersion"]
        assert "Packaging Best Dock Energy %s (build %s)." % shown in log, log
        return shown

    assert version_of() == ("1.0.0", "3")
    git("commit", "--quiet", "--allow-empty", "-m", "commit 3")
    assert version_of() == ("1.0.0", "4")
    assert version_of(TOKENBAR_VERSION="1.2.0") == ("1.2.0", "4")
    assert version_of(TOKENBAR_BUILD="900") == ("1.0.0", "900")
    # A shallow clone, or a folder that is not its own checkout (this one sits inside the repository's .build),
    # would count the wrong history.
    shallow = root / ".git/shallow"
    shallow.write_text(git("rev-parse", "HEAD") + "\n")
    run("Cannot number the build from a shallow clone")
    assert version_of(TOKENBAR_BUILD="7") == ("1.0.0", "7")
    shallow.unlink()
    (root / ".git").rename(root / "git-aside")
    run("is not a git checkout; set TOKENBAR_BUILD")
    assert version_of(TOKENBAR_BUILD="8") == ("1.0.0", "8")
    (root / "git-aside").rename(root / ".git")

    # Without notarization nothing is written to dist/ and no notary, Gatekeeper or disk image tool runs.
    verify_previous_downloads()
    run(None, MOCK_LOG=str(tool_log), **developer)
    assert notary_calls() == []
    verify_previous_downloads()

    def assert_download(log, name):
        digest = hashlib.sha256((dist / name).read_bytes()).hexdigest()
        assert f"Created {dist.resolve() / name}\nSHA-256 {digest}  {name}\n" in log, log

    def assert_zip(name):
        with zipfile.ZipFile(dist / name) as archive:
            names = archive.namelist()
            assert all(entry in ("LICENSE.txt", "THIRD_PARTY_NOTICES.txt") or
                       entry.startswith(("Best Dock Energy.app/", "__MACOSX/")) for entry in names), names
            assert archive.read("LICENSE.txt") == (root / "LICENSE").read_bytes()
            assert archive.read("THIRD_PARTY_NOTICES.txt") == notices_source.read_bytes()
            # The zip is made after stapling, so the app in it carries its ticket.
            assert archive.read("Best Dock Energy.app/Contents/CodeResources") == b"ticket"
            info = plistlib.loads(archive.read("Best Dock Energy.app/Contents/Info.plist"))
            assert info["CFBundleIdentifier"] == "io.github.meerkatmonster.BestDockEnergy"

    def steps(calls):
        return [" ".join(line.split()[:3]) if line.startswith("xcrun") else line.split()[0] for line in calls]

    app_steps = ["xcrun notarytool submit", "xcrun stapler staple", "xcrun stapler validate", "spctl"]

    # Notarized: submit, staple, validate, assess, then the zip.
    log = run(None, MOCK_LOG=str(tool_log), **notarized)
    assert steps(notary_calls()) == app_steps
    assert "Notarization accepted BestDockEnergy-1.0.0-upload.zip (submission 0000-zip)." in log
    assert "source=Notarized Developer ID" in log and "Notarized and stapled." in log
    assert "not notarized" not in log and "earlier run" not in log
    assert sorted(path.name for path in dist.iterdir()) == ["BestDockEnergy-1.0.0.zip"]
    assert_download(log, "BestDockEnergy-1.0.0.zip")
    assert_zip("BestDockEnergy-1.0.0.zip")
    assert (output / "Contents/CodeResources").read_text() == "ticket"

    # With the disk image: the app first, then the image is made, signed, notarized, stapled and assessed.
    log = run(None, TOKENBAR_DMG="1", TOKENBAR_VERSION="1.1.0", MOCK_LOG=str(tool_log), **notarized)
    calls = notary_calls()
    assert steps(calls) == app_steps + ["hdiutil", "codesign", "codesign"] + app_steps, calls
    image_signing = calls[len(app_steps) + 1]
    assert image_signing.startswith("codesign --force --timestamp --sign " + "D" * 40 + " "), image_signing
    assert calls[len(app_steps) + 2].startswith("codesign --verify --strict "), calls
    assert sorted(path.name for path in dist.iterdir()) == [
        "BestDockEnergy-1.0.0.zip", "BestDockEnergy-1.1.0.dmg", "BestDockEnergy-1.1.0.zip"]
    for name in ("BestDockEnergy-1.1.0.zip", "BestDockEnergy-1.1.0.dmg"):
        assert_download(log, name)
    assert_zip("BestDockEnergy-1.1.0.zip")
    image, ticket = (dist / "BestDockEnergy-1.1.0.dmg").read_text().split("\n")
    assert json.loads(image) == {
        "entries": {"Best Dock Energy.app": "bundle", "Applications": "/Applications",
                    "LICENSE.txt": "bundle", "THIRD_PARTY_NOTICES.txt": "bundle"}, "stapled": True}
    assert ticket == "ticket"
    # A rebuild without the image says the one already there is old.
    log = run(None, TOKENBAR_VERSION="1.1.0", **notarized)
    assert "BestDockEnergy-1.1.0.dmg is from an earlier run" in log

print("Best Dock Energy packaging tests passed.")
PY
