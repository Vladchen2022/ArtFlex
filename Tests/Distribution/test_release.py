from contextlib import ExitStack
import importlib.util
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


MODULE = Path(__file__).resolve().parents[2] / "Platform/macOS/Distribution/release.py"
SPEC = importlib.util.spec_from_file_location("artflex_release", MODULE)
release = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(release)


class ReleasePreflightTests(unittest.TestCase):
    def test_stale_build_is_rejected_with_python_optimization(self):
        with tempfile.TemporaryDirectory() as products:
            manifest = Path(products) / "BuildManifest.json"
            manifest.write_text(json.dumps({"sourceFingerprint": "out-of-date"}))
            result = subprocess.run(
                [sys.executable, "-O", str(MODULE), "verify-products", products],
                capture_output=True, text=True
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Source changed since build", result.stderr)


class InstallationTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.source = self.root / "candidate.app"
        self.target = self.root / "Applications/ArtFlex.app"
        for bundle, contents in ((self.source, "new"), (self.target, "old")):
            bundle.mkdir(parents=True)
            (bundle / "identity").write_text(contents)

        def run(args, **kwargs):
            if args[0] == "pgrep":
                return subprocess.CompletedProcess(args, 1)
            if args[0] == "ditto":
                shutil.copytree(args[1], args[2])
                return subprocess.CompletedProcess(args, 0)
            raise AssertionError(args)

        controls = ExitStack()
        self.addCleanup(controls.close)
        controls.enter_context(patch.object(release, "ROOT", self.root))
        controls.enter_context(patch.object(release.subprocess, "run", side_effect=run))
        controls.enter_context(patch("builtins.print"))

    def identity(self, path):
        return (path / "identity").read_text()

    def backup_record(self):
        record, = (self.root / ".build/install-backups").glob("*.json")
        return json.loads(record.read_text())

    def test_replacement_is_atomic_and_preserves_verified_backup(self):
        swap = release.swap_installed_bundles

        def observe(staging, target):
            self.assertEqual(self.identity(target), "old")
            self.assertEqual(self.identity(staging), "new")
            swap(staging, target)
            self.assertEqual(self.identity(target), "new")
            self.assertEqual(self.identity(staging), "old")

        with patch.object(release, "verify_app"), patch.object(release, "swap_installed_bundles", side_effect=observe):
            release.install(self.source, self.target)
        record = self.backup_record()
        self.assertEqual(record["sha256"], release.tree_digest(Path(record["backup"])))
        self.assertEqual(self.identity(Path(record["backup"])), "old")
        self.assertEqual(self.identity(self.target), "new")

    def test_failed_exchange_leaves_old_bundle_in_place(self):
        with patch.object(release, "verify_app"), patch.object(release, "swap_installed_bundles", side_effect=OSError):
            with self.assertRaises(OSError):
                release.install(self.source, self.target)
        self.assertEqual(self.identity(self.target), "old")
        self.assertFalse(list(self.target.parent.glob(".artflex-install-*")))

    def test_post_install_validation_failure_exchanges_old_bundle_back(self):
        def verify(path):
            if path == self.target:
                self.assertEqual(self.identity(path), "new")
                raise ValueError("invalid installed bundle")

        with patch.object(release, "verify_app", side_effect=verify):
            with self.assertRaises(ValueError):
                release.install(self.source, self.target)
        self.assertEqual(self.identity(self.target), "old")
        self.assertFalse(list(self.target.parent.glob(".artflex-install-*")))

    def test_failed_rollback_keeps_original_bundle_and_verified_copy(self):
        swap = release.swap_installed_bundles

        def observe(staging, target):
            if self.identity(target) == "new":
                raise OSError("rollback unavailable")
            swap(staging, target)

        def verify(path):
            if path == self.target:
                raise ValueError("invalid installed bundle")

        with patch.object(release, "verify_app", side_effect=verify), patch.object(
            release, "swap_installed_bundles", side_effect=observe
        ):
            with self.assertRaisesRegex(RuntimeError, "Staging preserved"):
                release.install(self.source, self.target)
        staging, = self.target.parent.glob(".artflex-install-*/ArtFlex.app")
        self.assertEqual(self.identity(staging), "old")
        self.assertEqual(self.identity(Path(self.backup_record()["backup"])), "old")


if __name__ == "__main__":
    unittest.main()
