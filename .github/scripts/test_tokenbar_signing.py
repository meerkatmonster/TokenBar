#!/usr/bin/env python3
"""Hermetic tests for the CI signing helper; no macOS credential tools run."""

import base64
import json
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[2] / "Scripts/tokenbar_ci_signing.sh"

# PATH contains only this stub (under three names) and explicitly allowed,
# non-privileged utilities. Unexpected credential commands fail closed.
STUB = r'''
import json
import os
from pathlib import Path
import sys

root = Path(os.environ["RUNNER_TEMP"])
name = Path(sys.argv[0]).name
args = sys.argv[1:]
keychain = str(root / "tokenbar-release.keychain-db")
state_path = root / "stub-state.json"
state = json.loads(state_path.read_text())
event = {"tool": name, "args": args}
if name == "security" and args[0] == "create-keychain":
    event["snapshots"] = {
        filename: (root / filename).read_text() if (root / filename).exists() else None
        for filename in ("tokenbar-original-keychains", "tokenbar-original-default-keychain")
    }
with (root / "commands.jsonl").open("a") as log:
    log.write(json.dumps(event) + "\n")

if name == "openssl" and args == ["rand", "-hex", "32"]:
    print("ab" * 32)
elif name == "security":
    command = args[0]
    if args == ["list-keychains", "-d", "user"]:
        for item in state["search"]:
            print("    " + json.dumps(item))
    elif args == ["default-keychain", "-d", "user"]:
        print("    " + json.dumps(state["default"]))
    elif command in ("list-keychains", "default-keychain") and args[1:4] == ["-d", "user", "-s"]:
        restoring = args[4:] == (state["original_search"] if command == "list-keychains"
                                else [state["original_default"]])
        if restoring and command in os.environ.get("STUB_FAIL_RESTORE", "").split(","):
            sys.exit(29)
        if command == "list-keychains":
            state["search"] = args[4:]
        else:
            assert len(args) == 5
            state["default"] = args[4]
    elif command == "create-keychain":
        assert args[-1] == keychain
        Path(keychain).write_text("synthetic keychain")
        # Real security may change these during creation. Catch late snapshots.
        state["search"] = [keychain]
        state["default"] = keychain
    elif command in ("set-keychain-settings", "unlock-keychain", "set-key-partition-list"):
        assert args[-1] == keychain
    elif command == "import":
        assert args[args.index("-k") + 1] == keychain
        assert Path(args[1]).read_bytes() == b"synthetic certificate"
        if os.environ.get("STUB_FAIL_IMPORT"):
            sys.exit(23)
    elif command == "delete-keychain":
        assert args == [command, keychain]
        Path(keychain).unlink()
    else:
        raise AssertionError("Unexpected security invocation: " + repr(args))
elif name == "xcrun":
    assert args[:3] == ["notarytool", "store-credentials", "tokenbar-ci"]
    assert args[args.index("--keychain") + 1] == keychain
    assert Path(args[args.index("--key") + 1]).read_text() == "synthetic private key\n"
else:
    raise AssertionError("Unexpected tool invocation: " + repr((name, args)))
state_path.write_text(json.dumps(state))
'''


class TokenBarSigningTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="tokenbar-signing-test-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.runner = self.root / "runner temp"
        self.runner.mkdir()
        self.home = self.root / "home"
        self.home.mkdir()
        self.keychain = self.runner / "tokenbar-release.keychain-db"
        self.original_search = [
            str(self.home / "Library/Keychains/login with spaces.keychain-db"),
            str(self.home / "Library/Keychains/another.keychain-db"),
        ]
        self.original_default = self.original_search[0]
        self.state_path = self.runner / "stub-state.json"
        self.state_path.write_text(json.dumps({
            "search": self.original_search,
            "default": self.original_default,
            "original_search": self.original_search,
            "original_default": self.original_default,
        }))
        for name in ("security", "xcrun", "openssl"):
            tool = self.bin / name
            tool.write_text(f"#!{sys.executable}\n" + STUB)
            tool.chmod(0o700)
        for name in ("base64", "rm"):
            source = shutil.which(name)
            self.assertIsNotNone(source)
            (self.bin / name).symlink_to(source)
        (self.bin / "python3").symlink_to(sys.executable)
        # Deliberately do not inherit developer credentials or a system PATH.
        self.env = {
            "PATH": str(self.bin),
            "HOME": str(self.home),
            "TMPDIR": str(self.runner),
            "RUNNER_TEMP": str(self.runner),
            "GITHUB_ACTIONS": "true",
            "GITHUB_ENV": str(self.root / "github-env"),
            "GITHUB_OUTPUT": str(self.root / "github-output"),
            "GITHUB_WORKSPACE": str(self.root),
            "TOKENBAR_SIGNING_P12": base64.b64encode(b"synthetic certificate").decode(),
            "TOKENBAR_SIGNING_P12_PASSWORD": "synthetic password",
            "TOKENBAR_SIGNING_IDENTITY": "Developer ID Application: Synthetic Test (FAKE123)",
            "TOKENBAR_ASC_KEY_ID": "FAKEKEY",
            "TOKENBAR_ASC_ISSUER_ID": "fake-issuer",
            "TOKENBAR_ASC_PRIVATE_KEY_P8": "synthetic private key\n",
        }

    def run_helper(self, action, *, env=None, expected=0):
        result = subprocess.run(
            ["/bin/bash", str(SCRIPT), action],
            cwd=self.root,
            env=self.env if env is None else env,
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        if expected == 0:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def events(self):
        log = self.runner / "commands.jsonl"
        return [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []

    def assert_removed(self, *names):
        for name in names:
            self.assertFalse((self.runner / name).exists(), name)

    def assert_cleanup_commands(self):
        commands = [event["args"] for event in self.events() if event["tool"] == "security"]
        restore_search = ["list-keychains", "-d", "user", "-s", *self.original_search]
        restore_default = ["default-keychain", "-d", "user", "-s", self.original_default]
        delete = ["delete-keychain", str(self.keychain)]
        self.assertIn(restore_search, commands)
        self.assertIn(restore_default, commands)
        self.assertIn(delete, commands)
        self.assertLess(commands.index(restore_search), commands.index(restore_default))
        self.assertLess(commands.index(restore_default), commands.index(delete))
        self.assert_removed(
            "tokenbar-release.keychain-db", "tokenbar-signing.p12", "tokenbar-notary.p8",
            "tokenbar-original-keychains", "tokenbar-original-default-keychain",
        )

    def test_setup_snapshots_before_create_and_scopes_profile_to_temporary_keychain(self):
        self.run_helper("setup")
        events = self.events()
        create = next(event for event in events if event["args"][0] == "create-keychain")
        snapshots = create["snapshots"]
        self.assertEqual(shlex.split(snapshots["tokenbar-original-keychains"]), self.original_search)
        self.assertEqual(shlex.split(snapshots["tokenbar-original-default-keychain"]),
                         [self.original_default])
        self.assertEqual(events[0]["args"], ["list-keychains", "-d", "user"])
        self.assertEqual(events[1]["args"], ["default-keychain", "-d", "user"])
        state = json.loads(self.state_path.read_text())
        self.assertEqual(state["search"], [str(self.keychain), *self.original_search])
        self.assertEqual(state["default"], str(self.keychain))
        profile = next(event["args"] for event in events if event["tool"] == "xcrun")
        self.assertEqual(profile, [
            "notarytool", "store-credentials", "tokenbar-ci", "--keychain", str(self.keychain),
            "--key", str(self.runner / "tokenbar-notary.p8"), "--key-id", "FAKEKEY",
            "--issuer", "fake-issuer",
        ])
        self.assertTrue(self.keychain.exists())
        self.assert_removed("tokenbar-signing.p12", "tokenbar-notary.p8")

    def test_cleanup_restores_search_and_default_then_deletes_keychain(self):
        self.run_helper("setup")
        self.run_helper("cleanup")
        self.assert_cleanup_commands()
        state = json.loads(self.state_path.read_text())
        self.assertEqual(state["search"], self.original_search)
        self.assertEqual(state["default"], self.original_default)
        # An always() cleanup can safely be repeated.
        self.run_helper("cleanup")

    def test_partial_import_failure_can_be_cleaned_up(self):
        self.run_helper("setup", env={**self.env, "STUB_FAIL_IMPORT": "1"}, expected=1)
        self.assertTrue(self.keychain.exists())
        self.assertFalse(any(event["tool"] == "xcrun" for event in self.events()))
        self.run_helper("cleanup")
        self.assert_cleanup_commands()
        state = json.loads(self.state_path.read_text())
        self.assertEqual(state["search"], self.original_search)
        self.assertEqual(state["default"], self.original_default)

    def test_cleanup_deletes_keychain_even_when_both_restores_fail(self):
        self.run_helper("setup")
        self.run_helper("cleanup", env={
            **self.env, "STUB_FAIL_RESTORE": "list-keychains,default-keychain",
        }, expected=1)
        self.assert_cleanup_commands()

    def test_missing_inputs_fail_before_external_commands(self):
        required = ["RUNNER_TEMP", *(name for name in self.env if name.startswith("TOKENBAR_"))]
        for name in required:
            for value in (None, ""):
                with self.subTest(name=name, value=value):
                    env = self.env.copy()
                    if value is None:
                        del env[name]
                    else:
                        env[name] = value
                    result = self.run_helper("setup", env=env, expected=1)
                    self.assertIn(name, result.stderr)
                    self.assertEqual(self.events(), [])
                    self.assertFalse(self.keychain.exists())

    def test_non_developer_id_identity_fails_before_external_commands(self):
        self.run_helper("setup", env={
            **self.env, "TOKENBAR_SIGNING_IDENTITY": "Apple Development: Synthetic Test",
        }, expected=1)
        self.assertEqual(self.events(), [])


if __name__ == "__main__":
    unittest.main()
