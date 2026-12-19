import importlib
import io
import json
from pathlib import Path
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import Mock, patch
from types import SimpleNamespace

SCRIPTS = Path(__file__).resolve().parents[2] / "PythonDistribution" / "Scripts"
sys.path.insert(0, str(SCRIPTS))
builder = importlib.import_module("build_mlx_vlm_server")
resource = importlib.import_module("build_xcode_framework_resource")
sys.path.pop(0)
nemo = builder.install_nemochonk


class NemoChonkPackagingTests(unittest.TestCase):
    def test_founder_pin_and_installer_are_in_the_build_signature(self):
        pin = nemo.manifest()
        source = pin["source"]
        self.assertRegex(source["commit"], r"^[0-9a-f]{40}$")
        self.assertRegex(source["sha256"], r"^[0-9a-f]{64}$")
        self.assertEqual(source["url"], "https://codeload.github.com/Neywa-Labs/mlx-vlm/tar.gz/" + source["commit"])
        self.assertIn(f"mlx-vlm=={pin['version']}", builder.DEFAULT_REQUIREMENTS.read_text().splitlines())
        self.assertEqual(set(pin["base_sha256"]), set(nemo.SPLICES))
        additions = set(pin["installed_sha256"]) - set(nemo.SPLICES)
        self.assertIn("models/mistral5/processing_mistral5.py", additions)
        self.assertIn("speculative/drafters/mistral5_mtp.py", additions)
        self.assertTrue(all(name.startswith("models/mistral5/") or name == "speculative/drafters/mistral5_mtp.py"
                            for name in additions))
        signature = builder.build_signature(
            asset=SimpleNamespace(name="fixture"), python_version="3.12.13", pbs_release="fixture",
            target="arm64", requirements=None, mlx_vlm_source=None, mlx_audio_source=None, skip_install=False,
        )
        self.assertEqual(signature["runtime_resources"]["Patches"]["nemochonk.json"],
                         builder.file_sha256(nemo.MANIFEST))
        self.assertEqual(signature["nemochonk_installer_sha256"], builder.file_sha256(Path(nemo.__file__)))

    def test_explicit_overlay_rejects_drift_before_writing_and_verifies_reuse(self):
        with tempfile.TemporaryDirectory() as directory:
            site = Path(directory)
            package = site / "mlx_vlm"
            package.mkdir()
            archive = site / "source.tar.gz"
            existing = package / "prompt_utils.py"
            model = "models/mistral5/__init__.py"
            original = b"# unchanged\n" * 72 + b"# release tail\n"
            new_line = b"# selected\n"
            with tarfile.open(archive, "w:gz") as tar:
                for name, data in [
                    ("prompt_utils.py", b"# unwanted\n" * 72 + new_line + b"# unwanted\n"),
                    (model, b"# native\n"),
                    ("server/openai.py", b"# unrelated\n"),
                ]:
                    info = tarfile.TarInfo(f"mlx-vlm-fixture/mlx_vlm/{name}")
                    info.size = len(data)
                    tar.addfile(info, io.BytesIO(data))
            expected = b"# unchanged\n" * 72 + new_line + b"# release tail\n"
            pin = {
                "version": "0.8.4",
                "source": {"commit": "fixture", "sha256": nemo.digest(archive.read_bytes())},
                "base_sha256": {existing.name: nemo.digest(original)},
                "installed_sha256": {model: nemo.digest(b"# native\n"), existing.name: nemo.digest(expected)},
            }
            with patch.object(nemo, "manifest", return_value=pin):
                existing.write_bytes(b"other release")
                with self.assertRaisesRegex(ValueError, "Unrecognized"):
                    nemo.install(site, archive)
                self.assertFalse((package / model).exists())
                existing.write_bytes(original)
                with patch.dict(pin["installed_sha256"], {existing.name: "0" * 64}):
                    with self.assertRaisesRegex(ValueError, "overlay output"):
                        nemo.install(site, archive)
                self.assertEqual(existing.read_bytes(), original)
                self.assertFalse((package / model).exists())
                nemo.install(site, archive)
                nemo.install(site, archive)
                self.assertEqual(existing.read_bytes(), expected)
                self.assertFalse((package / "server").exists())
                archive.write_bytes(b"corrupt")
                with self.assertRaisesRegex(ValueError, "checksum"):
                    nemo.install(site, archive)
                nemo.verify(site)
                (package / model).unlink()
                with self.assertRaisesRegex(ValueError, "Missing or changed"):
                    nemo.verify(site)


class OverlayPackagingTests(unittest.TestCase):
    def test_runtime_packages_every_overlay_module(self):
        with tempfile.TemporaryDirectory() as directory:
            destination = Path(directory)
            with patch.object(builder, "site_packages_dir", return_value=destination):
                builder.install_overlay(destination)
            for source in (builder.OVERLAY_SERVER, builder.OVERLAY_CLUSTER, builder.OVERLAY_SPEECH, *builder.OVERLAY_DISTRIBUTED):
                self.assertEqual((destination / source.name).read_bytes(), source.read_bytes())

    def test_overlay_change_invalidates_cached_runtime(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "nativ_cluster.py"
            arguments = dict(asset=SimpleNamespace(name="fixture"), python_version="3.12.13", pbs_release="fixture", target="arm64", requirements=None, mlx_vlm_source=None, mlx_audio_source=None, skip_install=False)
            with patch.object(builder, "OVERLAY_CLUSTER", source):
                source.write_text("version = 1")
                before = builder.build_signature(**arguments)
                source.write_text("version = 2")
                after = builder.build_signature(**arguments)
            self.assertNotEqual(before["overlay_cluster_sha256"], after["overlay_cluster_sha256"])


class PythonResourceReuseTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.output = Path(self.directory.name).resolve() / "runtime"
        self.output.mkdir()
        self.sentinel = self.output / "installed-runtime"
        self.sentinel.write_text("preserve until rebuilt")
        self.signature = {"builder_sha256": "current", "requirements_sha256": "current"}
        self.patch(builder, "build_signature", return_value=self.signature)
        self.verify = self.patch(builder, "verify_distribution")
        self.install = self.patch(
            builder, "install_python", return_value=self.output / "python"
        )

    def patch(self, target, attribute, **kwargs):
        patcher = patch.object(target, attribute, **kwargs)
        value = patcher.start()
        self.addCleanup(patcher.stop)
        return value

    def run_builder(self, *options):
        with patch.object(
            sys, "argv", ["builder", "--output", str(self.output), *options]
        ):
            builder.main()

    def test_matching_signature_verifies_without_reinstalling(self):
        builder.write_stamp(self.output, self.signature)
        self.run_builder("--reuse-only")
        self.verify.assert_called_once_with(self.output, expect_mlx_vlm=True)
        self.install.assert_not_called()
        self.assertTrue(self.sentinel.exists())

    def test_stale_missing_and_corrupt_stamps_fail_without_mutating_runtime(self):
        for stamp in (None, "not json", json.dumps({"builder_sha256": "old"})):
            with self.subTest(stamp=stamp):
                path = self.output / builder.BUILD_STAMP
                if stamp is not None:
                    path.write_text(stamp)
                with self.assertRaisesRegex(
                    SystemExit, "Rebuild without NATIV_SKIP_PYTHON_RESOURCE_BUILD"
                ):
                    self.run_builder("--reuse-only")
                self.assertEqual(self.sentinel.read_text(), "preserve until rebuilt")
        self.install.assert_not_called()
        self.verify.assert_not_called()

    def test_missing_output_is_not_created_in_reuse_mode(self):
        self.output = self.output / "missing"
        with self.assertRaisesRegex(SystemExit, "missing or stale"):
            self.run_builder("--reuse-only")
        self.assertFalse(self.output.exists())
        self.install.assert_not_called()

    def test_matching_stamp_does_not_hide_invalid_distribution(self):
        builder.write_stamp(self.output, self.signature)
        self.verify.side_effect = RuntimeError("missing capability group")
        with self.assertRaisesRegex(RuntimeError, "missing capability group"):
            self.run_builder("--reuse-only")
        self.install.assert_not_called()

    def test_normal_build_replaces_stale_runtime_then_stamps_verified_result(self):
        builder.write_stamp(self.output, {"requirements_sha256": "old"})
        stages = Mock()
        for name in (
            "install_requirements",
            "install_studio",
            "install_overlay",
            "install_model_capabilities_manifest",
            "write_or_build_launcher",
            "verify_distribution",
        ):
            stages.attach_mock(self.patch(builder, name), name)
        stages.write_or_build_launcher.return_value = self.output / "bin/launcher"
        self.run_builder()
        self.assertFalse(self.sentinel.exists())
        self.install.assert_called_once()
        self.assertEqual(
            [call[0] for call in stages.mock_calls],
            [
                "install_requirements",
                "install_studio",
                "install_overlay",
                "install_model_capabilities_manifest",
                "write_or_build_launcher",
                "verify_distribution",
            ],
        )
        self.assertEqual(builder.read_stamp(self.output), self.signature)

    def test_xcode_skip_still_invokes_builder_and_propagates_stale_failure(self):
        self.patch(
            resource, "default_mlx_vlm_source", return_value=Path("/local/mlx-vlm")
        )
        self.patch(resource, "default_mlx_audio_source", return_value=None)
        run = self.patch(
            resource.subprocess, "run", side_effect=RuntimeError("stale runtime")
        )
        sign = self.patch(resource, "sign_embedded_code")
        with patch.dict(
            resource.os.environ, {"NATIV_SKIP_PYTHON_RESOURCE_BUILD": "YES"}
        ), patch.object(sys, "argv", ["resource", str(self.output)]):
            with self.assertRaisesRegex(RuntimeError, "stale runtime"):
                resource.main()
        command = run.call_args.args[0]
        self.assertIn("--reuse-only", command)
        self.assertEqual(command[-2:], ["--mlx-vlm-source", "/local/mlx-vlm"])
        sign.assert_not_called()


if __name__ == "__main__":
    unittest.main()
