#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$ROOT/.build"

python3 - "$ROOT" <<'PY'
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

repo = Path(sys.argv[1])

with tempfile.TemporaryDirectory(prefix="tokenbar-package-test.", dir=repo / ".build") as temp:
    root = Path(temp)
    scripts = root / "Scripts"
    scripts.mkdir()
    for name in ("package_tokenbar.sh", "sparkle_signing_paths.sh"):
        shutil.copy2(repo / "Scripts" / name, scripts / name)
    # Token Bar's icon, as Scripts/tokenbar_icon.sh leaves it.
    icon_source = root / "Resources/TokenBar/AppIcon/TokenBar.icns"
    icon_source.parent.mkdir(parents=True)
    icon_source.write_bytes(b"icns token bar icon")
    # The generated notices, which upstream's resources copy puts in the bundle.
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
        "CodexBar key": ("CodexBar and CodexBarCLI", "Token Bar and CodexBarCLI"),
        "open_ja": ("CodexBarを開く", "Token Barを開く"),
        "open_zh": ("打开CodexBar", "打开Token Bar"),
        "ko": ("CodexBar가 사용량을 새로 고칩니다", "Token Bar가 사용량을 새로 고칩니다"),
        "hyphen": ("Blocks CodexBar-owned Keychain access", "Blocks Token Bar-owned Keychain access"),
        "de": ("Die CodexBar-Nutzung", "Die Token Bar-Nutzung"),
        "sv": ("CodexBars lokala konfigurationsfil", "Token Bars lokala konfigurationsfil"),
        "sentence": ("Turn CodexBar on. CodexBar's icon", "Turn Token Bar on. Token Bar's icon"),
        "technical": (
            "~/Library/Logs/CodexBar/ CodexBar.app CodexBar_CodexBarCore CodexBarStatus com.steipete.CodexBar",
            "~/Library/Logs/CodexBar/ CodexBar.app CodexBar_CodexBarCore CodexBarStatus com.steipete.CodexBar",
        ),
    }
    original_strings = "".join(f'"{key}" = "{value}";\n' for key, (value, _) in renamed_strings.items())
    strings = locale / "Localizable.strings"
    strings.write_text(original_strings)
    (locale / "Localizable.strings.bak").write_text("invalid plist; must be ignored")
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
    for name in ("codesign", "security", "otool"):
        (mock_bin / name).symlink_to(mock.name)

    environment = {key: value for key, value in os.environ.items() if not key.startswith(("TOKENBAR_", "MOCK_"))}
    environment.update(PATH=f"{mock_bin}{os.pathsep}{os.environ['PATH']}", TOKENBAR_SKIP_BUILD="1",
                       TOKENBAR_INPUT_APP=str(source), TOKENBAR_PAUSE_HELPER=str(pause_helper),
                       MOCK_EXPECTED_ID="A" * 40, MOCK_STATE=str(root / "mock-state.json"),
                       MOCK_CERTIFICATES=str(root / "certificates.json"))
    output = root / "Token Bar.app"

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
        ("TOKENBAR_VERSION", "1.2.3.4"), ("TOKENBAR_BUILD", "1\n2"),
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
        ("icon", "Contents/Resources/Icon-classic.icns is not Token Bar's icon"),
        ("notices", "THIRD_PARTY_NOTICES.txt is missing or out of date"),
        ("type-description", "An exported type is still described with upstream's name"),
    ):
        run(expected, MOCK_FAILURE=failure)
        verify_previous_output()

    # The icon must exist before any work starts.
    icon_source.rename(root / "icon-aside")
    run("Missing Token Bar's icon")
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
    verify_previous_output()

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
                    "Contents/Helpers/CodexBarClaudeWatchdog", "Contents/Helpers/TokenBarPauseHelper", "CodexBar.app"]
    local_note = ("Note: local build; not for public distribution; Gatekeeper on other Macs will block it until it is "
                  "signed with Developer ID and notarized.")
    tool_log = root / "tools.log"

    def signing_calls():
        calls = tool_log.read_text().splitlines()
        tool_log.unlink()
        return calls, [line for line in calls if line.startswith("codesign --force")]

    def assert_signing_order(signs):
        targets = [line.rsplit(" ", 1)[1] for line in signs]
        assert sorted(Path(target).name for target in targets[:2]) == ["extra-tool", "libextra.dylib"], targets
        assert len(targets) == 2 + len(sparkle_order) + len(helper_order), targets
        for target, suffix in zip(targets[2:], sparkle_order + helper_order):
            assert target.endswith("/" + suffix), (target, suffix)

    def assert_icons():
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
    assert "Verified Token Bar's icon in Icon.icns and Icon-classic.icns" in log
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
        assert "--deep" not in line and ("--entitlements" in line) == line.endswith("/CodexBar.app"), line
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
    assert info["NSCalendarsFullAccessUsageDescription"] == "Token Bar shows your next calendar event beside the Dock."
    assert info["NSAppleEventsUsageDescription"] == "Token Bar opens your terminal app to run the command you chose."
    assert "SUFeedURL" not in info and "SUPublicEDKey" not in info
    assert info["SUEnableAutomaticChecks"] is info["SUAutomaticallyUpdate"] is False
    assert info["TokenBarFeatures"] is True
    assert info["NSHumanReadableCopyright"] == (
        "Token Bar changes © 2026 the Token Bar contributors. Based on CodexBar © 2026 Peter Steinberger. "
        "MIT License.")
    assert info["UTExportedTypeDeclarations"] == [{
        "UTTypeIdentifier": "com.steipete.codexbar.menu-layout-item",
        "UTTypeDescription": "Token Bar menu bar layout token",
    }]
    assert (output / "Contents/Resources/TokenBar/THIRD_PARTY_NOTICES.txt").read_text() == "Test notices\n"
    new_resources = output / "Contents/Resources"
    new_locale = new_resources / "en.lproj"
    assert plistlib.loads((new_locale / strings.name).read_bytes()) == {
        key: renamed for key, (_, renamed) in renamed_strings.items()
    }
    entry = plistlib.loads((new_locale / "Localizable.stringsdict").read_bytes())["CodexBar key"]
    assert entry["NSStringLocalizedFormatKey"] == "%#@events@ in Token Bar"
    assert entry["events"]["other"] == "%d events in Token Bar"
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

print("Token Bar packaging tests passed.")
PY
