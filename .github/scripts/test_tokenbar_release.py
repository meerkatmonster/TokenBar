import hashlib
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location("tokenbar_release", Path(__file__).with_name("tokenbar-release.py"))
release = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(release)


class TokenBarReleaseTests(unittest.TestCase):
    def test_version_and_independent_asset_names(self):
        self.assertEqual(release.version("1.0.0"), "1.0.0")
        for invalid in ("v1.0.0", "1", "01.0.0", "1.0.0-beta.1", "1.0.0\n", "1.0.0;id", "../1.0.0"):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                release.version(invalid)
        self.assertIn("BestDockEnergy-1.0.0.dmg", release.assets("1.0.0"))
        self.assertFalse(any("CodexBar" in name for name in release.assets("1.0.0")))

    def test_missing_credentials_reports_names_not_values(self):
        with self.assertRaises(ValueError) as failure:
            release.credentials({"TOKENBAR_SIGNING_P12": "SECRET"})
        self.assertNotIn("SECRET", str(failure.exception))
        self.assertIn("TOKENBAR_ASC_KEY_ID", str(failure.exception))
        env = dict.fromkeys(release.CREDENTIALS, "value")
        with self.assertRaises(ValueError):
            release.credentials(env)
        env["TOKENBAR_SIGNING_IDENTITY"] = "Developer ID Application: Test (TESTTEAM01)"
        release.credentials(env)

    def test_metadata_rejects_upstream_and_unconfigured_gate(self):
        valid = {"CFBundleIdentifier": "io.github.meerkatmonster.BestDockEnergy", "CFBundleShortVersionString": "1.0.0",
                 "CFBundleVersion": "123", "TokenBarFeatures": True, "LSMinimumSystemVersion": "14.0",
                 "SUEnableAutomaticChecks": False, "SUAutomaticallyUpdate": False}
        release.check_metadata(valid, "1.0.0", "123")
        for key, value in (("CFBundleIdentifier", "com.steipete.codexbar"), ("TokenBarFeatures", False),
                           ("CFBundleVersion", "122"), ("SUFeedURL", "https://example.invalid/appcast.xml"),
                           ("SUPublicEDKey", ""), ("SUAutomaticallyUpdate", None), ("SUEnableAutomaticChecks", True)):
            with self.subTest(key=key), self.assertRaises(ValueError):
                release.check_metadata(dict(valid, **{key: value}), "1.0.0", "123")

    def make_inventory(self, root):
        for name in release.assets("1.0.0")[:-1]:
            (root / name).write_text(name)
        (root / "SOURCE.json").write_text(json.dumps({"version": "1.0.0", "sha": "a" * 40}))
        (root / "SHA256SUMS.txt").write_text("".join(
            f"{hashlib.sha256((root / name).read_bytes()).hexdigest()}  {name}\n"
            for name in release.assets("1.0.0")[:-1]))

    def test_inventory_rejects_tampering_and_extras(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.make_inventory(root)
            release.verify_inventory(root, "1.0.0", "a" * 40)
            with self.assertRaises(ValueError):
                release.verify_inventory(root, "1.0.0", "b" * 40)
            (root / "signing.p12").write_text("must not upload")
            with self.assertRaises(ValueError):
                release.verify_inventory(root, "1.0.0", "a" * 40)
            (root / "signing.p12").unlink()
            (root / "BestDockEnergy-1.0.0.zip").write_text("tampered")
            with self.assertRaises(ValueError):
                release.verify_inventory(root, "1.0.0", "a" * 40)
            self.make_inventory(root)
            (root / "THIRD_PARTY_NOTICES.txt").unlink()
            (root / "THIRD_PARTY_NOTICES.txt").symlink_to(root / "SOURCE.json")
            with self.assertRaises(ValueError):
                release.verify_inventory(root, "1.0.0", "a" * 40)

    def test_source_is_pinned_to_dispatched_main_commit(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "output"
            env = {"TOKENBAR_VERSION": "1.0.0", "GITHUB_REF": "refs/heads/main",
                   "GITHUB_SHA": "a" * 40, "GITHUB_OUTPUT": str(output)}
            with patch.dict(os.environ, env), patch.object(release, "run", return_value="a" * 40):
                release.source()
                self.assertIn("sha=" + "a" * 40, output.read_text())
                with patch.dict(os.environ, {"GITHUB_REF": "refs/heads/untrusted"}), self.assertRaises(ValueError):
                    release.source()
                with patch.dict(os.environ, {"GITHUB_SHA": "b" * 40}), self.assertRaises(ValueError):
                    release.source()

    def test_publication_uses_draft_verified_bytes_and_distinct_tag(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.make_inventory(root)
            calls = []

            def fake_run(*args):
                calls.append(args)
                if args[:2] == ("gh", "api"):
                    return "a" * 40 if "--jq" in args else "[]"
                if args[:3] == ("gh", "release", "download"):
                    destination = Path(args[args.index("--dir") + 1])
                    for name in release.assets("1.0.0"):
                        (destination / name).write_bytes((root / name).read_bytes())
                if "isDraft,targetCommitish,tagName" in args:
                    return json.dumps({"isDraft": True, "targetCommitish": "a" * 40, "tagName": "bde-v1.0.0"})
                return "https://example.invalid/release"

            env = {"TOKENBAR_VERSION": "1.0.0", "RELEASE_SHA": "a" * 40,
                   "GITHUB_REPOSITORY": "meerkatmonster/best-dock-energy"}
            with patch.dict(os.environ, env), patch.object(release, "DIST", root), \
                    patch.object(release, "run", side_effect=fake_run):
                release.publish()
            commands = [args[2] for args in calls if args[:2] == ("gh", "release")]
            self.assertEqual(commands, ["create", "upload", "download", "view", "edit", "view"])
            create = next(args for args in calls if args[:3] == ("gh", "release", "create"))
            self.assertEqual(create[3], "bde-v1.0.0")
            self.assertIn("--draft", create)
            self.assertEqual(create[create.index("--target") + 1], "a" * 40)

    def test_ci_payload_uses_the_committed_release_notes(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            stage = root / "stage"
            stage.mkdir()
            notes = root / "docs/release-notes/1.0.0.md"
            notes.parent.mkdir(parents=True)
            notes.write_text("# Reviewed notes\n\nProvided as is.\n")
            notices = root / "Sources/CodexBar/Resources/TokenBar/THIRD_PARTY_NOTICES.txt"
            notices.parent.mkdir(parents=True)
            notices.write_text("notices")
            for name in release.assets("1.0.0")[:2]:
                (stage / name).write_text(name)
            tracked = []

            def fake_run(*args):
                if args[:2] == ("git", "ls-files"):
                    tracked.append(args[-1])
                    return args[-1]
                if args[0] == "git":
                    return "a" * 40
                if args[0] in ("ditto", "hdiutil") and args[1] != "detach":
                    folder = Path(args[-1] if args[0] == "ditto" else args[-2])
                    folder.mkdir()
                    (folder / "THIRD_PARTY_NOTICES.txt").write_bytes(notices.read_bytes())
                    (folder / "Applications").symlink_to("/Applications")
                return ""

            with patch.dict(os.environ, {"TOKENBAR_VERSION": "1.0.0"}, clear=True), \
                    patch.object(release, "ROOT", root), patch.object(release, "verify_app"), \
                    patch.object(release, "run", side_effect=fake_run):
                release.payload(stage)
                self.assertEqual((stage / "RELEASE-NOTES.md").read_bytes(), notes.read_bytes())
                self.assertEqual(tracked, [str(notes)])
                notes.unlink()
                with self.assertRaises(ValueError):
                    release.release_notes("1.0.0")

    def test_local_release_verifies_notes_downloads_and_main_before_promotion(self):
        sha = "a" * 40
        for failure in (None, "unpushed", "moved", "wrong draft", "late tag", "dirty", "tamper"):
            with self.subTest(failure=failure), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                dist = root / "dist"
                dist.mkdir()
                notes = root / "docs/release-notes/1.0.0.md"
                notes.parent.mkdir(parents=True)
                notes.write_text("Reviewed notes")
                notices = root / "Sources/CodexBar/Resources/TokenBar/THIRD_PARTY_NOTICES.txt"
                notices.parent.mkdir(parents=True)
                notices.write_text("notices")
                for name in release.assets("1.0.0")[:2]:
                    (dist / name).write_text(name)
                uploads = {}
                commands = []

                def fake_run(*args):
                    if args[:3] == ("git", "rev-parse", "--is-shallow-repository"):
                        return "false"
                    if args[:2] == ("git", "status"):
                        return " M file" if failure == "dirty" else ""
                    if args[0] == "git":
                        return sha
                    if args[0] in ("ditto", "hdiutil") and args[1] != "detach":
                        folder = Path(args[-1] if args[0] == "ditto" else args[-2])
                        folder.mkdir()
                        (folder / "THIRD_PARTY_NOTICES.txt").write_bytes(notices.read_bytes())
                        (folder / "Applications").symlink_to("/Applications")
                    if args[:2] == ("gh", "api"):
                        if "--jq" in args:
                            return "b" * 40 if failure == "unpushed" or (uploads and failure == "moved") else sha
                        if uploads and failure == "late tag":
                            return '[{"ref":"refs/tags/bde-v1.0.0"}]'
                        return "[]"
                    if args[:2] == ("gh", "release"):
                        commands.append(args[2])
                        self.assertEqual(args[args.index("--repo") + 1], release.REPO)
                        if args[2] == "create":
                            self.assertEqual(Path(args[-1]).read_bytes(), notes.read_bytes())
                        if args[2] == "upload":
                            uploads.update({Path(p).name: Path(p).read_bytes() for p in args[6:]})
                        if args[2] == "download":
                            for name, data in uploads.items():
                                (Path(args[-1]) / name).write_bytes(data)
                            if failure == "tamper":
                                (Path(args[-1]) / "SHA256SUMS.txt").write_text("wrong")
                        if args[2] == "view":
                            return json.dumps({"isDraft": failure != "wrong draft", "targetCommitish": sha,
                                               "tagName": "bde-v1.0.0"})
                    return ""

                with patch.dict(os.environ, {"TOKENBAR_VERSION": "1.0.0"}, clear=True), \
                        patch.object(release, "ROOT", root), patch.object(release, "DIST", dist), \
                        patch.object(Path, "cwd", return_value=root), patch.object(release, "verify_app"), \
                        patch.object(release, "run", side_effect=fake_run):
                    if failure:
                        with self.assertRaises(ValueError):
                            release.local_publish()
                        self.assertNotIn("edit", commands)
                    else:
                        release.local_publish()
                        self.assertEqual(set(uploads), set(release.assets("1.0.0")))
                        self.assertEqual(commands, ["create", "upload", "download", "view", "edit", "view"])

    def test_publication_refuses_existing_release_or_tag(self):
        for api_result in ('[[{"tag_name":"bde-v1.0.0"}]]', '[]'):
            with self.subTest(result=api_result), patch.dict(os.environ, {
                "TOKENBAR_VERSION": "1.0.0", "RELEASE_SHA": "a" * 40,
                "GITHUB_REPOSITORY": "meerkatmonster/best-dock-energy",
            }), patch.object(release, "verify_inventory"), patch.object(release, "run", side_effect=[
                api_result, '[{"ref":"refs/tags/bde-v1.0.0"}]',
            ]) as mocked, self.assertRaises(ValueError):
                release.publish()
            self.assertTrue(all(call.args[:2] == ("gh", "api") for call in mocked.call_args_list))

    def test_bundle_manifest_includes_resources_helpers_and_symlinks(self):
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory)
            (app / "main").write_text("same executable")
            (app / "resource").write_text("original")
            (app / "link").symlink_to("resource")
            original = release.bundle_manifest(app)
            (app / "resource").write_text("changed")
            self.assertNotEqual(original, release.bundle_manifest(app))
            (app / "resource").write_text("original")
            self.assertEqual(original, release.bundle_manifest(app))
            (app / "link").unlink()
            (app / "link").symlink_to("main")
            self.assertNotEqual(original, release.bundle_manifest(app))

    def test_ci_requires_successful_latest_exact_main_push(self):
        good = {"id": 1, "head_sha": "a" * 40, "event": "push", "head_branch": "main",
                "head_repository": {"full_name": "meerkatmonster/best-dock-energy"},
                "status": "completed", "conclusion": "success"}
        with patch.dict(os.environ, {"GITHUB_REPOSITORY": "meerkatmonster/best-dock-energy", "GITHUB_SHA": "a" * 40}):
            with patch.object(release, "run", return_value=json.dumps({"workflow_runs": [good]})):
                release.require_ci()
            for invalid in ([], [dict(good, event="pull_request")], [dict(good, head_sha="b" * 40)],
                            [dict(good, head_branch="feature")],
                            [good, dict(good, id=2, conclusion="failure")],
                            [good, dict(good, id=2, status="in_progress", conclusion=None)]):
                with self.subTest(runs=invalid), patch.object(release, "run", return_value=json.dumps({
                    "workflow_runs": invalid,
                })), self.assertRaises(ValueError):
                    release.require_ci()

    def test_publication_failure_never_promotes_draft(self):
        for failure in ("upload", "download", "tamper", "api"):
            with self.subTest(failure=failure), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                self.make_inventory(root)
                calls = []

                def fake_run(*args):
                    calls.append(args)
                    if args[:2] == ("gh", "api"):
                        if failure == "api":
                            raise release.subprocess.CalledProcessError(1, args)
                        return "[]"
                    if args[:3] == ("gh", "release", failure):
                        raise release.subprocess.CalledProcessError(1, args)
                    if args[:3] == ("gh", "release", "download"):
                        destination = Path(args[args.index("--dir") + 1])
                        for name in release.assets("1.0.0"):
                            (destination / name).write_bytes((root / name).read_bytes())
                        (destination / "BestDockEnergy-1.0.0.zip").write_text("tampered")
                    return ""

                with patch.dict(os.environ, {"TOKENBAR_VERSION": "1.0.0", "RELEASE_SHA": "a" * 40,
                                             "GITHUB_REPOSITORY": "meerkatmonster/best-dock-energy"}), \
                        patch.object(release, "DIST", root), patch.object(release, "run", side_effect=fake_run), \
                        self.assertRaises((ValueError, release.subprocess.CalledProcessError)):
                    release.publish()
                self.assertFalse(any(args[:3] == ("gh", "release", "edit") for args in calls))


if __name__ == "__main__":
    unittest.main()
