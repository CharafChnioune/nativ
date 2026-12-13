import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from scripts import local_update as u
from scripts.fork_info import generate

OLD = "1" * 40
NEW = "2" * 40


class LocalUpdateTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def test_metadata_tracks_baseline_without_reusing_stale_tag(self):
        base = dict(upstream_repository="Neywa-Labs/nativ", integrated_sha=NEW,
                    tag_identities={"v0.4.5": OLD})
        info = generate({}, base)
        self.assertEqual(info["NativUpstreamSHA"], NEW)
        self.assertEqual(info["NativUpstreamTag"], "")
        base["tag_identities"]["v1.0.2"] = NEW
        self.assertEqual(generate({}, base)["NativUpstreamTag"], "v1.0.2")
        base["integrated_sha"] = "development"
        with self.assertRaises(ValueError):
            generate({}, base)

    def test_no_build_for_metadata_docs_or_tests(self):
        for path in ["Docs/note.md", "README.md", "Tests/NativTests/X.swift", "scripts/tests/test.py",
                     ".github/workflows/ci.yml", "website/data/history.json", "Configuration/UpstreamBaseline.json"]:
            self.assertFalse(u.app_change(path), path)
        for path in ["Sources/Nativ/X.swift", "Configuration/Fork.xcconfig", "scripts/sign_macos_local.py",
                     "Sources/Nativ/Resources/Help.md", "PythonDistribution/MusicRuntimes/locks/requirements.txt",
                     "Nativ.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved", "Makefile"]:
            self.assertTrue(u.app_change(path), path)

    def test_release_display_only_accepts_upstream_stable_tags(self):
        base = "https://github.com/Neywa-Labs/nativ/releases/tag/"
        with patch.object(u, "run", side_effect=[base + "v1.0.2", base + "v1.0.3rc1", base.replace("Labs", "Fake") + "v1.0.2"]):
            self.assertEqual(u.latest_release(), "v1.0.2")
            self.assertEqual(u.latest_release(), "")
            self.assertEqual(u.latest_release(), "")

    def test_real_git_diff_checks_ancestry_and_deleted_sources(self):
        def git(*args):
            return subprocess.check_output(["git", "-c", "user.name=Tests", "-c", "user.email=tests@example.test",
                                            *args], cwd=self.root, text=True).strip()
        def commit():
            git("add", ".")
            git("commit", "-qm", "test")
            return git("rev-parse", "HEAD")
        git("init", "-q")
        code = self.root / "file.swift"
        code.write_text("test")
        first = commit()
        (self.root / "README.md").write_text("notes")
        docs = commit()
        code.rename(self.root / "archive.md")
        moved = commit()
        self.assertFalse(u.app_diff(self.root, first, docs))
        self.assertTrue(u.app_diff(self.root, first, moved))
        with self.assertRaisesRegex(ValueError, "diverged"):
            u.app_diff(self.root, moved, first)

    def test_same_revision_no_checkout_or_execution(self):
        with patch.object(u, "head", return_value=OLD), patch.object(u, "run") as run:
            self.assertEqual(u.inspect_main(self.root, OLD), (OLD, False))
            run.assert_not_called()
            for wrong in ("development", OLD + "-dirty", "main", "HEAD"):
                with self.assertRaises(ValueError):
                    u.inspect_main(self.root, wrong)
            with self.assertRaisesRegex(ValueError, "changed"):
                u.inspect_main(self.root, OLD, NEW)

    def test_rejects_certificate_change_or_wrong_app(self):
        with patch.object(u, "verified", side_effect=["cert1", "cert2"]):
            with self.assertRaisesRegex(ValueError, "signature"):
                u.verify_pair(self.root, OLD, NEW)
        (self.root / "Contents").mkdir()
        (self.root / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "wrong"}))
        with self.assertRaisesRegex(ValueError, "identity"):
            u.verified(self.root, OLD)

    @unittest.skipUnless(sys.platform == "darwin", "requires Darwin RENAME_SWAP")
    def test_actual_atomic_swap_and_startup_failure_rollback(self):
        app, candidate = self.root / "Installed.app", self.root / "Candidate.app"
        backup = self.root / "backup"
        for path, version in [(app, OLD), (candidate, NEW)]:
            path.mkdir()
            (path / "version").write_text(version)
        backup.mkdir()
        def startup(_):
            self.assertEqual((app / "version").read_text(), NEW)
            raise ValueError("startup")
        with patch.object(u, "APP", app), patch.object(u, "CACHE", self.root), \
                patch.object(u, "verify_pair"), patch.object(u, "verified"), patch.object(u, "snapshot"), \
                patch.object(u, "app_pids", return_value=set()), \
                patch.object(u, "launch_and_verify", side_effect=startup), patch.object(u, "run") as launch:
            with self.assertRaisesRegex(ValueError, "startup"):
                u.replace(candidate, OLD, NEW, backup)
            self.assertEqual((app / "version").read_text(), OLD)
            self.assertEqual((candidate / "version").read_text(), NEW)
            launch.assert_called_once_with("/usr/bin/open", app)

    def test_failed_checks_do_not_touch_installed_copy(self):
        with patch.object(u, "verify_pair", side_effect=ValueError("signature")), patch.object(u, "swap") as swap:
            with self.assertRaisesRegex(ValueError, "signature"):
                u.replace(self.root, OLD, NEW, self.root)
            swap.assert_not_called()

    def test_dock_relaunch_during_snapshot_blocks_swap(self):
        with patch.object(u, "verify_pair"), patch.object(u, "snapshot"), \
                patch.object(u, "app_pids", side_effect=[set(), {100}]), patch.object(u, "swap") as swap:
            with self.assertRaisesRegex(ValueError, "busy"):
                u.replace(self.root, OLD, NEW, self.root)
            swap.assert_not_called()
