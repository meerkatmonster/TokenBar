#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$ROOT/.build"

python3 - "$ROOT" <<'PY'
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
    original_info = {
        "CFBundlePackageType": "APPL",
        "CFBundleExecutable": "CodexBar",
        "CFBundleIdentifier": "com.steipete.codexbar",
        "SUFeedURL": "https://example.invalid",
        "SUPublicEDKey": "c2FtcGxlIGtleQ==",
        "SUEnableAutomaticChecks": "yes",
        "SUAutomaticallyUpdate": True,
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

    # Keep signature and identity operations entirely synthetic. Real plist
    # parsing, bundle copying, staging, and publication run against the fixture.
    mock_bin = root / "bin"
    mock_bin.mkdir()
    mock = mock_bin / "mock-tool"
    mock.write_text(r"""#!/usr/bin/env python3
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
if tool == "security":
    assert args == ["find-identity", "-p", "codesigning"]
    if failure == "expired":
        print(f'  1) {fingerprint} "Token Bar Dev" (CSSMERR_TP_CERT_EXPIRED)')
    else:
        print(f'  1) {fingerprint} "Token Bar Dev" (CSSMERR_TP_NOT_TRUSTED)')
    if failure == "ambiguous":
        print('  2) ' + "B" * 40 + ' "Token Bar Dev"')
    print('  Valid identities only')
elif tool == "otool":
    if target.read_text() == "test Mach-O marker":
        print("MH_MAGIC_64 ARM64 ALL 0x00", "DYLIB" if target.name == "Sparkle" else "EXECUTE")
elif "--force" in args:
    assert args[args.index("--sign") + 1] == os.environ["MOCK_EXPECTED_ID"], args
    assert "--options" not in args
    if "--entitlements" in args:
        shutil_path = Path(args[args.index("--entitlements") + 1])
        (target.parent / "mock-entitlements").write_bytes(shutil_path.read_bytes())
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
        if failure.startswith("plist:"):
            key = failure.removeprefix("plist:")
            path = target / "Contents/Info.plist"
            info = plistlib.loads(path.read_bytes())
            info[key] = 0 if key.startswith("SU") else "unexpected"
            path.write_bytes(plistlib.dumps(info))
    elif failure == "source-seal":
        sys.exit("mock input signature verification failure")
elif "-dv" in args:
    team = os.environ.get("MOCK_TEAM", "not set")
    if failure == "team" and target.suffix == ".app":
        team = "OTHERTEAM0"
    if failure == "helper-team" and target.name == "TokenBarPauseHelper":
        team = "OTHERTEAM0"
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
                       MOCK_EXPECTED_ID="A" * 40)
    output = root / "Token Bar.app"

    def run(expected, *arguments, **overrides):
        result = subprocess.run([str(scripts / "package_tokenbar.sh"), *arguments],
                                env=dict(environment, **overrides), capture_output=True, text=True)
        if expected is None:
            assert result.returncode == 0, result.stdout + result.stderr
        else:
            assert result.returncode != 0 and expected in result.stderr, result.stdout + result.stderr
        assert not list(root.glob(".build/tokenbar-package.*")), "Stage left behind"
        return result.stdout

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
        "NSCalendarsFullAccessUsageDescription", "SUEnableAutomaticChecks", "SUAutomaticallyUpdate", "SUFeedURL",
        "SUPublicEDKey", "TokenBarFeatures",
    ):
        run(key, MOCK_FAILURE=f"plist:{key}")
        verify_previous_output()
    for failure, expected in (
        ("sign", "mock signing failure"), ("verify", "mock signature verification failure"),
        ("team", "App signature team differs"), ("entitlements", "Signed entitlements disagree"),
        ("helper-team", "Pause helper signature team differs"),
        ("leftover", "Test or widget resources are still in the staged app"),
    ):
        run(expected, MOCK_FAILURE=failure)
        verify_previous_output()

    tool_log = root / "tools.log"
    log = run(None, "debug", TOKENBAR_IDENTITY="a" * 40, MOCK_FAILURE="ambiguous",
              TOKENBAR_BUNDLE_ID="dev.tokenbar.debugVariant", TOKENBAR_VERSION="2.3.4", TOKENBAR_BUILD="16",
              TOKENBAR_GROUP_PREFIX="FALLBACK01", MOCK_TEAM="SIGNTEAM01", MOCK_LOG=str(tool_log))
    assert "Verified signed app group: SIGNTEAM01.com.steipete.codexbar.debug" in log
    assert "embedded pause helper (dev.tokenbar.debugVariant.pause-helper)" in log
    embedded = output / "Contents/Helpers/TokenBarPauseHelper"
    assert embedded.read_text() == "test Mach-O marker" and not embedded.is_symlink()
    assert embedded.stat().st_mode & 0o777 == 0o755
    assert pause_helper.read_text() == "test Mach-O marker"
    # The helper is signed with its own identifier and the chosen identity, before the app's outer seal.
    calls = tool_log.read_text().splitlines()
    signs = [index for index, line in enumerate(calls) if line.startswith("codesign --force")]
    helper_sign = [index for index in signs
                   if "--identifier dev.tokenbar.debugVariant.pause-helper" in calls[index]
                   and calls[index].endswith("/Contents/Helpers/TokenBarPauseHelper")]
    app_sign = [index for index in signs if calls[index].endswith("/CodexBar.app")]
    assert len(helper_sign) == 1 and len(app_sign) == 1 and helper_sign[0] < app_sign[0], calls
    assert any(line.startswith("codesign --verify --strict -R =identifier \"dev.tokenbar.debugVariant.pause-helper\" "
                               "and certificate leaf = H\"" + "A" * 40 + "\"") for line in calls), calls
    assert not marker.exists()
    info = plistlib.loads((output / "Contents/Info.plist").read_bytes())
    assert info["CFBundleIdentifier"] == info["CodexBarDefaultsDomain"] == "dev.tokenbar.debugVariant"
    assert info["CodexBarTeamID"] == "FALLBACK01"
    assert info["CFBundleShortVersionString"] == "2.3.4" and info["CFBundleVersion"] == "16"
    assert info["NSCalendarsFullAccessUsageDescription"] == "Token Bar shows your next calendar event beside the Dock."
    assert "SUFeedURL" not in info and "SUPublicEDKey" not in info
    assert info["SUEnableAutomaticChecks"] is info["SUAutomaticallyUpdate"] is False
    assert info["TokenBarFeatures"] is True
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

    shutil.rmtree(output)
    # Missing updater keys are added as booleans and an absent feed stays absent.
    for key in ("SUFeedURL", "SUEnableAutomaticChecks", "SUAutomaticallyUpdate"):
        original_info.pop(key)
    info_path.write_bytes(plistlib.dumps(original_info))
    log = run(None, TOKENBAR_IDENTITY="-", MOCK_EXPECTED_ID="-")
    assert "Verified signed app group: TOKENBAR01.com.steipete.codexbar" in log
    info = plistlib.loads((output / "Contents/Info.plist").read_bytes())
    assert "SUFeedURL" not in info
    assert info["SUEnableAutomaticChecks"] is info["SUAutomaticallyUpdate"] is False

print("Token Bar packaging tests passed.")
PY
