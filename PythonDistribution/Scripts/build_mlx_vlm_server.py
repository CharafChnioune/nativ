#!/usr/bin/env python3
from __future__ import annotations

import argparse
import hashlib
import json
import importlib.util
import os
import platform
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
from urllib.parse import quote
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable

import install_nemochonk
from generate_model_capabilities_manifest import MANIFEST_FILENAME
from generate_model_capabilities_manifest import (
    generate_model_capabilities_manifest,
    validate_manifest,
)


REPO_ROOT = Path(__file__).resolve().parents[2]
PYTHON_DISTRIBUTION_ROOT = REPO_ROOT / "PythonDistribution"
LAUNCHER_SOURCE = PYTHON_DISTRIBUTION_ROOT / "Launcher" / "mlx_vlm_server_launcher.c"
OVERLAY_SERVER = PYTHON_DISTRIBUTION_ROOT / "Overlay" / "nativ_server.py"
OVERLAY_CLUSTER = PYTHON_DISTRIBUTION_ROOT / "Overlay" / "nativ_cluster.py"
OVERLAY_DISTRIBUTED = tuple(PYTHON_DISTRIBUTION_ROOT / "Overlay" / name for name in (
    "nativ_cluster_plan.py", "nativ_cluster_transport.py", "nativ_cluster_assets.py", "nativ_peers.py", "nativ_routing.py",
    "nativ_discover_fit.py", "nativ_discover_metadata.py"))
OVERLAY_SPEECH = PYTHON_DISTRIBUTION_ROOT / "Overlay" / "nativ_speech_helper.py"
OVERLAY_PACKAGES = tuple(PYTHON_DISTRIBUTION_ROOT / "Overlay" / name for name in (
    "nativ_generation", "nativ_music", "nativ_video", "nativ_speech_vad", "nativ_earlybird",
    "nativ_studio"))
STUDIO_REQUIREMENTS = PYTHON_DISTRIBUTION_ROOT / "Requirements" / "studio-crew-macos-arm64.txt"
RUNTIME_RESOURCES = tuple(PYTHON_DISTRIBUTION_ROOT / name for name in (
    "MusicRuntimes", "VideoRuntimes", "CodecRuntime", "Patches"))
CODEC_MANAGED_OUTPUT = REPO_ROOT / "dist" / "codec-runtime"

MODEL_CAPABILITIES_MANIFEST_GENERATOR = Path(__file__).with_name(
    "generate_model_capabilities_manifest.py"
)
DEFAULT_PYTHON_VERSION = "3.12.13"
DEFAULT_PBS_RELEASE = "20260508"
DEFAULT_PBS_ASSET = (
    "cpython-3.12.13+20260508-aarch64-apple-darwin-install_only_stripped.tar.gz"
)
DEFAULT_REQUIREMENTS = (
    PYTHON_DISTRIBUTION_ROOT
    / "Requirements"
    / "mlx-vlm-server-macos-arm64.txt"
)
DEFAULT_OUTPUT = REPO_ROOT / "dist" / "mlx-vlm-server"
DEFAULT_CACHE = REPO_ROOT / ".cache" / "python-build-standalone"
BUILD_STAMP = ".mlx-vlm-server-build.json"
LATEST_RELEASE_JSON = (
    "https://raw.githubusercontent.com/astral-sh/python-build-standalone/"
    "latest-release/latest-release.json"
)
GITHUB_RELEASE_API = "https://api.github.com/repos/astral-sh/python-build-standalone/releases/tags/{tag}"
GITHUB_RELEASE_DOWNLOAD = (
    "https://github.com/astral-sh/python-build-standalone/releases/download/{tag}/{asset}"
)


@dataclass(frozen=True)
class Asset:
    name: str
    url: str


def log(message: str) -> None:
    print(f"==> {message}", flush=True)


def fetch_json(url: str) -> dict:
    request = urllib.request.Request(url, headers={"User-Agent": "nativ-builder"})
    with urllib.request.urlopen(request) as response:
        return json.load(response)


def resolve_release_tag(release: str) -> str:
    if release != "latest":
        return release

    metadata = fetch_json(LATEST_RELEASE_JSON)
    return metadata["tag"]


def host_target_triple() -> str:
    system = platform.system()
    machine = platform.machine().lower()

    if system == "Darwin":
        if machine in {"arm64", "aarch64"}:
            return "aarch64-apple-darwin"
        if machine in {"x86_64", "amd64"}:
            return "x86_64-apple-darwin"
    if system == "Linux":
        if machine in {"x86_64", "amd64"}:
            return "x86_64-unknown-linux-gnu"
        if machine in {"arm64", "aarch64"}:
            return "aarch64-unknown-linux-gnu"
    if system == "Windows":
        if machine in {"x86_64", "amd64"}:
            return "x86_64-pc-windows-msvc"
        if machine in {"arm64", "aarch64"}:
            return "aarch64-pc-windows-msvc"

    raise SystemExit(f"Unsupported host platform: {system} {platform.machine()}")


def version_key(name: str) -> tuple[int, ...]:
    match = re.search(r"^cpython-(\d+)\.(\d+)\.(\d+)", name)
    if not match:
        return ()
    return tuple(int(part) for part in match.groups())


def release_assets(tag: str) -> list[Asset]:
    data = fetch_json(GITHUB_RELEASE_API.format(tag=tag))
    return [Asset(name=asset["name"], url=asset["browser_download_url"]) for asset in data["assets"]]


def asset_from_name(tag: str, name: str) -> Asset:
    return Asset(
        name=name,
        url=GITHUB_RELEASE_DOWNLOAD.format(tag=quote(tag), asset=quote(name)),
    )


def select_asset(
    assets: Iterable[Asset],
    *,
    python_version: str,
    target: str,
    stripped: bool,
) -> Asset:
    escaped_version = re.escape(python_version)
    flavor = "install_only_stripped" if stripped else "install_only"
    pattern = re.compile(
        rf"^cpython-{escaped_version}(?:\.\d+(?:[a-z0-9.]*)?)?\+\d+-"
        rf"{re.escape(target)}-{flavor}\.tar\.(?:gz|zst|zstd)$"
    )
    candidates = [
        asset
        for asset in assets
        if pattern.match(asset.name)
        and "freethreaded" not in asset.name
        and "debug" not in asset.name
    ]

    if not candidates and stripped:
        return select_asset(
            assets,
            python_version=python_version,
            target=target,
            stripped=False,
        )

    if not candidates:
        raise SystemExit(
            f"No python-build-standalone asset found for Python {python_version} on {target}"
        )

    return sorted(candidates, key=lambda asset: version_key(asset.name))[-1]


def download(url: str, destination: Path) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True)
    if destination.exists():
        log(f"Using cached {destination.name}")
        return

    log(f"Downloading {url}")
    tmp = destination.with_suffix(destination.suffix + ".tmp")
    request = urllib.request.Request(url, headers={"User-Agent": "nativ-builder"})
    with urllib.request.urlopen(request) as response, tmp.open("wb") as handle:
        shutil.copyfileobj(response, handle)
    tmp.replace(destination)


def safe_extract_tar(archive: Path, destination: Path) -> None:
    destination.mkdir(parents=True, exist_ok=True)

    if archive.name.endswith((".tar.zst", ".tar.zstd")):
        if shutil.which("tar") is None:
            raise SystemExit("A tar executable is required to extract zstd archives")
        subprocess.run(["tar", "-xf", str(archive), "-C", str(destination)], check=True)
        return

    with tarfile.open(archive) as tar:
        if sys.version_info >= (3, 12):
            tar.extractall(destination, filter="data")
        else:
            tar.extractall(destination)


def find_install_root(extracted: Path) -> Path:
    candidates = [extracted / "python" / "install", extracted / "install"]
    for candidate in candidates:
        if python_executable(candidate).exists():
            return candidate

    for candidate in extracted.rglob("bin/python3"):
        return candidate.parents[1]

    raise SystemExit(f"Could not locate Python install root under {extracted}")


def python_executable(prefix: Path) -> Path:
    if os.name == "nt":
        return prefix / "python.exe"
    return prefix / "bin" / "python3"


def run(command: list[str], *, env: dict[str, str] | None = None) -> None:
    log(" ".join(command))
    subprocess.run(command, check=True, env=env)


def file_sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def relative_or_absolute(path: Path) -> str:
    try:
        return str(path.relative_to(REPO_ROOT))
    except ValueError:
        return str(path)


def git_output(cwd: Path, args: list[str]) -> str | None:
    try:
        return subprocess.check_output(
            ["git", "-C", str(cwd), *args],
            text=True,
            stderr=subprocess.DEVNULL,
        ).strip()
    except (OSError, subprocess.CalledProcessError):
        return None


def validate_mlx_vlm_source(path: Path) -> Path:
    source = path.resolve()
    if not (source / "pyproject.toml").exists():
        raise SystemExit(f"Missing pyproject.toml in local mlx-vlm source: {source}")
    if not (source / "mlx_vlm").exists():
        raise SystemExit(f"Missing mlx_vlm package in local mlx-vlm source: {source}")
    return source


def validate_mlx_audio_source(path: Path) -> Path:
    source = path.resolve()
    if not (source / "pyproject.toml").exists():
        raise SystemExit(f"Missing pyproject.toml in local mlx-audio source: {source}")
    if not (source / "mlx_audio").exists():
        raise SystemExit(f"Missing mlx_audio package in local mlx-audio source: {source}")
    return source


def build_signature(
    *,
    asset: Asset,
    python_version: str,
    pbs_release: str,
    target: str,
    requirements: Path | None,
    mlx_vlm_source: Path | None,
    mlx_audio_source: Path | None,
    skip_install: bool,
) -> dict[str, object]:
    return {
        "version": 7,
        "asset": asset.name,
        "python_version": python_version,
        "pbs_release": pbs_release,
        "target": target,
        "requirements": str(requirements.relative_to(REPO_ROOT)) if requirements else None,
        "requirements_sha256": file_sha256(requirements) if requirements else None,
        "studio_requirements_sha256": file_sha256(STUDIO_REQUIREMENTS),
        "mlx_vlm_source": relative_or_absolute(mlx_vlm_source) if mlx_vlm_source else None,
        "mlx_vlm_source_branch": (
            git_output(mlx_vlm_source, ["branch", "--show-current"])
            if mlx_vlm_source
            else None
        ),
        "mlx_vlm_source_head": (
            git_output(mlx_vlm_source, ["rev-parse", "HEAD"])
            if mlx_vlm_source
            else None
        ),
        "mlx_vlm_source_status": (
            git_output(mlx_vlm_source, ["status", "--short", "--untracked-files=no"])
            if mlx_vlm_source
            else None
        ),
        "mlx_audio_source": (
            relative_or_absolute(mlx_audio_source) if mlx_audio_source else None
        ),
        "mlx_audio_source_branch": (
            git_output(mlx_audio_source, ["branch", "--show-current"])
            if mlx_audio_source
            else None
        ),
        "mlx_audio_source_head": (
            git_output(mlx_audio_source, ["rev-parse", "HEAD"])
            if mlx_audio_source
            else None
        ),
        "mlx_audio_source_status": (
            git_output(mlx_audio_source, ["status", "--short", "--untracked-files=no"])
            if mlx_audio_source
            else None
        ),
        "launcher_sha256": file_sha256(LAUNCHER_SOURCE),
        "overlay_server_sha256": file_sha256(OVERLAY_SERVER),
        "overlay_cluster_sha256": file_sha256(OVERLAY_CLUSTER),
        "distributed_modules": {p.name: file_sha256(p) for p in OVERLAY_DISTRIBUTED},
        "overlay_speech_sha256": file_sha256(OVERLAY_SPEECH),
        "overlay_packages": {path.name: tree_fingerprint(path) for path in OVERLAY_PACKAGES},
        "runtime_resources": {path.name: tree_fingerprint(path) for path in RUNTIME_RESOURCES},
        "nemochonk_installer_sha256": file_sha256(Path(install_nemochonk.__file__)),
        "codec_managed": tree_fingerprint(CODEC_MANAGED_OUTPUT) if CODEC_MANAGED_OUTPUT.is_dir() else None,
        "model_capabilities_manifest_generator_sha256": file_sha256(
            MODEL_CAPABILITIES_MANIFEST_GENERATOR
        ),
        "builder_sha256": file_sha256(Path(__file__)),
        "skip_install": skip_install,
    }


def read_stamp(output: Path) -> dict[str, object] | None:
    stamp = output / BUILD_STAMP
    if not stamp.exists():
        return None
    try:
        return json.loads(stamp.read_text())
    except json.JSONDecodeError:
        return None


def write_stamp(output: Path, signature: dict[str, object]) -> None:
    (output / BUILD_STAMP).write_text(
        json.dumps(signature, indent=2, sort_keys=True) + "\n"
    )


def has_valid_stamp(output: Path, signature: dict[str, object]) -> bool:
    return read_stamp(output) == signature


def install_python(asset: Asset, cache_dir: Path, output: Path, force: bool) -> Path:
    archive = cache_dir / asset.name
    download(asset.url, archive)

    python_dir = output / "python"
    if python_dir.exists() and not force:
        log(f"Using existing Python at {python_dir}")
        return python_dir

    if python_dir.exists():
        shutil.rmtree(python_dir)

    with tempfile.TemporaryDirectory(prefix="pbs-", dir=str(REPO_ROOT / "build")) as tmp_name:
        extracted = Path(tmp_name)
        log(f"Extracting {archive.name}")
        safe_extract_tar(archive, extracted)
        install_root = find_install_root(extracted)
        shutil.copytree(install_root, python_dir, symlinks=True)

    return python_dir


def launcher_contents() -> str:
    return """#!/usr/bin/env bash
set -euo pipefail

SELF="${BASH_SOURCE[0]}"
while [ -L "$SELF" ]; do
  DIR="$(cd -P "$(dirname "$SELF")" >/dev/null 2>&1 && pwd)"
  SELF="$(readlink "$SELF")"
  case "$SELF" in
    /*) ;;
    *) SELF="$DIR/$SELF" ;;
  esac
done

BIN_DIR="$(cd -P "$(dirname "$SELF")" >/dev/null 2>&1 && pwd)"
ROOT_DIR="$(cd "$BIN_DIR/.." >/dev/null 2>&1 && pwd)"

export PYTHONHOME="$ROOT_DIR/python"
export PYTHONNOUSERSITE=1

PARENT_PID="$PPID"
LAUNCHER_PID="$$"
"$ROOT_DIR/python/bin/python3" -m nativ_server "$@" &
CHILD_PID="$!"

request_child_shutdown() {
  kill -TERM "$CHILD_PID" >/dev/null 2>&1 || true
  (
    sleep 3
    kill -KILL "$CHILD_PID" >/dev/null 2>&1 || true
  ) &
}

terminate_child() {
  local signal_name="$1"
  kill "-$signal_name" "$CHILD_PID" >/dev/null 2>&1 || true
  (
    sleep 3
    kill -KILL "$CHILD_PID" >/dev/null 2>&1 || true
  ) &
  local killer_pid="$!"

  set +e
  wait "$CHILD_PID"
  local status="$?"
  set -e

  kill "$killer_pid" >/dev/null 2>&1 || true
  exit "$status"
}

monitor_parent() {
  while kill -0 "$CHILD_PID" >/dev/null 2>&1; do
    local current_parent
    current_parent="$(ps -o ppid= -p "$LAUNCHER_PID" 2>/dev/null | tr -d ' ')"
    if [[ -z "$current_parent" || "$current_parent" != "$PARENT_PID" ]]; then
      request_child_shutdown
      exit 0
    fi
    sleep 0.1
  done
}

monitor_parent &
MONITOR_PID="$!"

cleanup_monitor() {
  kill "$MONITOR_PID" >/dev/null 2>&1 || true
}

trap cleanup_monitor EXIT
trap 'terminate_child TERM' TERM
trap 'terminate_child INT' INT
trap 'terminate_child HUP' HUP
trap 'terminate_child QUIT' QUIT

set +e
wait "$CHILD_PID"
STATUS="$?"
set -e

exit "$STATUS"
"""


def write_launcher(output: Path) -> Path:
    launcher = output / "bin" / "mlx-vlm-server"
    launcher.write_text(launcher_contents())
    launcher.chmod(launcher.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    return launcher


def build_native_launcher(output: Path) -> Path | None:
    compiler = shutil.which("cc")
    if compiler is None or os.name == "nt":
        return None

    launcher = output / "bin" / "mlx-vlm-server"
    run(
        [
            compiler,
            "-O2",
            "-Wall",
            "-Wextra",
            "-o",
            str(launcher),
            str(LAUNCHER_SOURCE),
        ]
    )
    return launcher


def write_or_build_launcher(output: Path) -> Path:
    launcher = build_native_launcher(output)
    if launcher is not None:
        return launcher
    log("No supported C compiler found; writing shell launcher")
    return write_launcher(output)


def install_mlx_vlm(
    python: Path,
    *,
    mlx_vlm_version: str | None,
    extra_pip_args: list[str],
) -> None:
    package = "mlx-vlm"
    if mlx_vlm_version:
        package = f"{package}=={mlx_vlm_version}"

    env = os.environ.copy()
    env["PYTHONNOUSERSITE"] = "1"

    run([str(python), "-m", "pip", "install", "--upgrade", "pip"], env=env)
    run(
        [str(python), "-m", "pip", "install", "--no-cache-dir", package, *extra_pip_args],
        env=env,
    )


def install_requirements(
    python: Path,
    *,
    requirements: Path,
    mlx_vlm_source: Path | None,
    mlx_audio_source: Path | None,
    extra_pip_args: list[str],
) -> None:
    if not requirements.exists():
        raise SystemExit(f"Missing requirements file: {requirements}")

    env = os.environ.copy()
    env["PYTHONNOUSERSITE"] = "1"

    command = [
        str(python),
        "-m",
        "pip",
        "install",
        "--only-binary=:all:",
        "-r",
        str(requirements),
    ]
    if mlx_vlm_source:
        log(f"Resolving requirements with local mlx-vlm source {mlx_vlm_source}")
        command.append(str(mlx_vlm_source))
    if mlx_audio_source:
        log(f"Resolving requirements with local mlx-audio source {mlx_audio_source}")
        command.append(str(mlx_audio_source))
    run([*command, *extra_pip_args], env=env)


def install_studio(python: Path, *, extra_pip_args: list[str]) -> None:
    # Keep CrewAI off the model server's import path. Never resolve or download
    # dependencies at runtime, or let pip replace packages from the MLX lock.
    vendor = python.parents[1] / "studio"
    run([str(python), "-I", "-B", "-m", "pip", "install", "--only-binary=:all:",
         "--no-compile", "--no-deps", "--require-hashes", "--target", str(vendor),
         "-r", str(STUDIO_REQUIREMENTS), *extra_pip_args])
    shutil.rmtree(vendor / "bin", ignore_errors=True)


def verify_studio(python: Path) -> None:
    """Run a real CrewAI kickoff with a simulated native model reply, offline."""
    request = {"role": "Broncontrole", "goal": "Controleer de bron", "input": "Onderzoek {staal}."}
    answer = '{"bewijs":"meting α"}'
    frames = "".join(json.dumps(item) + "\n" for item in (request, {"answer": answer}))
    with tempfile.TemporaryDirectory(prefix="studio-check-") as directory:
        result = subprocess.run(
            [str(python), "-I", "-B", "-m", "nativ_studio"],
            cwd=directory, env={"PATH": "/usr/bin:/bin", "HOME": directory, "TMPDIR": directory},
            input=frames, capture_output=True, encoding="utf-8", timeout=60,
        )
        lines = result.stdout.split("\n")
        if result.returncode or len(lines) != 3:
            raise ValueError(f"Studio kickoff failed: {result.stdout[:300]} {result.stderr[-300:]}")
        model, output = (json.loads(line) for line in lines[:2])
        if (model.get("kind") != "model"
                or not all(item in model["text"] for item in request.values())
                or output != {"kind": "result", "text": answer}
                or any(Path(directory).iterdir())):
            raise ValueError("Invalid Studio model exchange or leftover execution data")


def install_local_mlx_vlm(
    python: Path,
    *,
    source: Path,
    extra_pip_args: list[str],
) -> None:
    env = os.environ.copy()
    env["PYTHONNOUSERSITE"] = "1"

    log(f"Installing mlx-vlm from local source {source}")
    run(
        [
            str(python),
            "-m",
            "pip",
            "install",
            "--upgrade",
            "pip",
            "setuptools",
            "wheel",
        ],
        env=env,
    )
    run(
        [
            str(python),
            "-m",
            "pip",
            "install",
            "--no-deps",
            "--force-reinstall",
            "--no-build-isolation",
            str(source),
            *extra_pip_args,
        ],
        env=env,
    )


def install_local_mlx_audio(
    python: Path,
    *,
    source: Path,
    extra_pip_args: list[str],
) -> None:
    env = os.environ.copy()
    env["PYTHONNOUSERSITE"] = "1"

    log(f"Installing mlx-audio from local source {source}")
    run(
        [
            str(python),
            "-m",
            "pip",
            "install",
            "--upgrade",
            "pip",
            "setuptools",
            "wheel",
        ],
        env=env,
    )
    run(
        [
            str(python),
            "-m",
            "pip",
            "install",
            "--no-deps",
            "--force-reinstall",
            "--no-build-isolation",
            str(source),
            *extra_pip_args,
        ],
        env=env,
    )


def site_packages_dir(output: Path) -> Path:
    matches = sorted((output / "python" / "lib").glob("python*/site-packages"))
    if not matches:
        raise SystemExit(f"Could not locate site-packages under {output / 'python' / 'lib'}")
    return matches[0]


def tree_fingerprint(root: Path) -> dict[str, str]:
    """Content and membership matter; deleted files invalidate the cache too."""
    root = Path(root)
    if not root.is_dir():
        raise SystemExit(f"Missing packaged source directory: {root}")
    inventory = {}
    for path in sorted(root.rglob("*")):
        relative = path.relative_to(root)
        if "__pycache__" in relative.parts or path.suffix in (".pyc", ".pyo"):
            continue
        if path.is_symlink():
            raise SystemExit(f"Packaged source may not contain symlinks: {path}")
        if path.is_file():
            inventory[relative.as_posix()] = file_sha256(path)
    return inventory


def replace_packaged_tree(source: Path, destination: Path) -> None:
    tree_fingerprint(source)  # Validate before replacing the managed destination.
    if destination.is_symlink():
        destination.unlink()
    elif destination.exists():
        shutil.rmtree(destination)
    shutil.copytree(source, destination, ignore=shutil.ignore_patterns("__pycache__", "*.pyc", "*.pyo"))


def install_overlay(output: Path, *, cache_dir: Path = DEFAULT_CACHE) -> None:
    site = site_packages_dir(output)
    for source in (OVERLAY_SERVER, OVERLAY_CLUSTER, OVERLAY_SPEECH, *OVERLAY_DISTRIBUTED):
        destination = site / source.name
        log(f"Installing runtime overlay {source.name}")
        shutil.copy2(source, destination)
    for source in OVERLAY_PACKAGES:
        replace_packaged_tree(source, site / source.name)
    for source in RUNTIME_RESOURCES:
        replace_packaged_tree(source, output / source.name)
    image_source = site / "mlx_vlm" / "server" / "openai.py"
    if image_source.is_file():
        image_execution_patch().apply(site)
    if (site / "mlx_vlm").is_dir():
        pin = install_nemochonk.manifest()["source"]
        archive = cache_dir / f"mlx-vlm-{pin['commit']}.tar.gz"
        download(pin["url"], archive)
        install_nemochonk.install(site, archive)
    if CODEC_MANAGED_OUTPUT.is_dir():
        # Sources/manifests remain beside a separately built, hash-receipted codec.
        replace_packaged_tree(CODEC_MANAGED_OUTPUT, output / "CodecRuntime" / "managed")


def image_execution_patch():
    script = PYTHON_DISTRIBUTION_ROOT / "Patches" / "apply_patch.py"
    spec = importlib.util.spec_from_file_location("nativ_image_packaging_patch", script)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def verify_packaged_resources(output: Path) -> None:
    site = site_packages_dir(output)
    for source in OVERLAY_PACKAGES:
        if tree_fingerprint(site / source.name) != tree_fingerprint(source):
            raise SystemExit(f"Packaged overlay differs: {source.name}")
    for source in RUNTIME_RESOURCES:
        actual = tree_fingerprint(output / source.name)
        if source.name == "CodecRuntime":
            actual = {key: value for key, value in actual.items() if not key.startswith("managed/")}
        if actual != tree_fingerprint(source):
            raise SystemExit(f"Packaged runtime resources differ: {source.name}")
    if CODEC_MANAGED_OUTPUT.is_dir():
        managed = output / "CodecRuntime" / "managed"
        actual = tree_fingerprint(managed)
        expected = tree_fingerprint(CODEC_MANAGED_OUTPUT)
        # Signing changes Mach-O bytes and the current hash receipt. Compare
        # immutable corresponding sources/build data, then verify current hashes.
        invariant = lambda inventory: {key: value for key, value in inventory.items()
                                       if not key.startswith("bin/") and key != "receipt.json"}
        if invariant(actual) != invariant(expected):
            raise SystemExit("Packaged managed codec differs from its prepared candidate")
        try:
            receipt = json.loads((managed / "receipt.json").read_text())
            identity = json.loads((output / "CodecRuntime" / "manifest.json").read_text())["id"]
            candidate = json.loads((CODEC_MANAGED_OUTPUT / "receipt.json").read_text())
            if receipt.get("id") != identity or receipt.get("build_files", receipt.get("files")) != candidate.get("build_files", candidate.get("files")):
                raise ValueError("identity or build provenance")
            for name in ("ffmpeg", "ffprobe"):
                if file_sha256(managed / "bin" / name) != receipt["files"]["bin/" + name]:
                    raise ValueError("hash")
        except (OSError, ValueError, KeyError) as error:
            raise SystemExit("Packaged managed codec receipt is invalid") from error


def install_model_capabilities_manifest(output: Path) -> None:
    destination = output / MANIFEST_FILENAME
    log(f"Generating model capability manifest {destination.name}")
    generate_model_capabilities_manifest(site_packages_dir(output), destination)


def verify_distribution(output: Path, *, expect_mlx_vlm: bool) -> None:
    python = python_executable(output / "python")
    launcher = output / "bin" / "mlx-vlm-server"

    run([str(python), "-c", "import sys; print(sys.version)"])
    if expect_mlx_vlm:
        try:
            install_nemochonk.verify(site_packages_dir(output))
        except (OSError, ValueError) as error:
            raise SystemExit(f"Packaged NemoChonk overlay verification failed: {error}") from error
        run(
            [
                str(python),
                "-c",
                "import importlib.util; "
                "raise SystemExit(0 if importlib.util.find_spec('mlx_vlm.server') else 1)",
            ]
        )
        run(
            [
                str(python),
                "-c",
                "import importlib.util; "
                "raise SystemExit(0 if all(importlib.util.find_spec(name) for name in "
                "('nativ_server','nativ_cluster','nativ_cluster_plan','nativ_cluster_transport','nativ_cluster_assets','nativ_peers','nativ_routing',"
                "'nativ_discover_fit','nativ_discover_metadata','nativ_speech_helper','nativ_generation','nativ_music','nativ_video')) else 1)",
            ]
        )
        env = os.environ.copy()
        env.pop("PYTHONPATH", None)
        env["PYTHONNOUSERSITE"] = "1"
        env["PYTHONHOME"] = str(output / "python")
        run([str(python), "-I", "-c",
             "import nativ_generation.contracts,nativ_music.catalog,nativ_video.catalog; "
             "import cv2,mlx_vlm.models.mistral5.processing_mistral5,mlx_vlm.speculative.drafters.mistral5_mtp; "
             "assert nativ_music.catalog.profiles(); assert nativ_video.catalog.profiles()"], env=env)
        verify_packaged_resources(output)
        verify_studio(python)
        try:
            image_execution_patch().verify(site_packages_dir(output))
        except (OSError, ValueError) as error:
            raise SystemExit("Packaged Images execution patch verification failed") from error
        manifest_path = output / MANIFEST_FILENAME
        if not manifest_path.exists():
            raise SystemExit(f"Missing model capability manifest: {manifest_path}")
        try:
            manifest = json.loads(manifest_path.read_text())
            validate_manifest(manifest)
            capabilities = manifest["capabilities"]
            if (manifest["package_versions"]["mlx-vlm"] != install_nemochonk.manifest()["version"]
                    or "mistral5" not in capabilities["language"]["generation_model_types"]
                    or capabilities["speculative_drafters"]["kinds"].get("mistral5_mtp") != "mtp"):
                raise RuntimeError("Missing or incompatible native Mistral 5 runtime")
        except (OSError, json.JSONDecodeError, RuntimeError) as error:
            raise SystemExit(
                f"Invalid model capability manifest: {manifest_path}: {error}"
            ) from error
    if not launcher.exists():
        raise SystemExit(f"Missing launcher: {launcher}")


def parse_args() -> argparse.Namespace:
    default_mlx_vlm_source = os.environ.get("MLX_VLM_SOURCE_PATH")
    default_mlx_audio_source = os.environ.get("MLX_AUDIO_SOURCE_PATH")
    parser = argparse.ArgumentParser(
        description="Build a relocatable mlx-vlm server distribution with python-build-standalone."
    )
    parser.add_argument(
        "--python-version",
        default=DEFAULT_PYTHON_VERSION,
        help="CPython version to use",
    )
    parser.add_argument(
        "--pbs-release",
        default=DEFAULT_PBS_RELEASE,
        help="python-build-standalone tag or latest",
    )
    parser.add_argument(
        "--pbs-asset",
        default=DEFAULT_PBS_ASSET,
        help="Exact python-build-standalone asset name, or auto to query GitHub releases",
    )
    parser.add_argument(
        "--target",
        default=None,
        help="Override python-build-standalone target triple",
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=DEFAULT_OUTPUT,
        help="Output directory",
    )
    parser.add_argument(
        "--cache-dir",
        type=Path,
        default=DEFAULT_CACHE,
        help="Download cache directory",
    )
    parser.add_argument(
        "--requirements",
        type=Path,
        default=DEFAULT_REQUIREMENTS,
        help="Pinned requirements file to install into the standalone Python",
    )
    parser.add_argument(
        "--no-requirements",
        action="store_true",
        help="Install mlx-vlm directly instead of using the pinned requirements file",
    )
    parser.add_argument(
        "--mlx-vlm-version",
        default=None,
        help="Pin mlx-vlm to an exact version",
    )
    parser.add_argument(
        "--mlx-vlm-source",
        type=Path,
        default=Path(default_mlx_vlm_source) if default_mlx_vlm_source else None,
        help="Resolve and install mlx-vlm from a local source checkout",
    )
    parser.add_argument(
        "--mlx-audio-source",
        type=Path,
        default=Path(default_mlx_audio_source) if default_mlx_audio_source else None,
        help="Resolve and install mlx-audio from a local source checkout",
    )
    parser.add_argument(
        "--pip-arg",
        action="append",
        default=[],
        help="Extra argument to pass through to pip install mlx-vlm",
    )
    parser.add_argument(
        "--skip-install",
        action="store_true",
        help="Do not install mlx-vlm",
    )
    parser.add_argument(
        "--require-codecs", action="store_true",
        default=os.environ.get("NATIV_REQUIRE_MANAGED_CODECS") == "YES",
        help="Fail if the source-pinned managed codec candidate has not been built",
    )
    cache_mode = parser.add_mutually_exclusive_group()
    cache_mode.add_argument(
        "--verify-only",
        action="store_true",
        help="Only verify an existing output tree",
    )
    cache_mode.add_argument(
        "--reuse-only",
        action="store_true",
        help="Require an existing runtime with a matching build signature; never rebuild",
    )
    cache_mode.add_argument("--force", action="store_true", help="Rebuild even if output exists")
    return parser.parse_args()


def main() -> None:
    args = parse_args()
    output = args.output.resolve()
    if args.require_codecs and not (CODEC_MANAGED_OUTPUT / "receipt.json").is_file():
        raise SystemExit("Managed codecs are required. Build PythonDistribution/CodecRuntime/manage.py first.")

    if args.verify_only:
        verify_distribution(output, expect_mlx_vlm=not args.skip_install)
        return

    (REPO_ROOT / "build").mkdir(exist_ok=True)
    tag = resolve_release_tag(args.pbs_release)
    target = args.target or host_target_triple()
    log(f"Using python-build-standalone release {tag} for {target}")

    if args.pbs_asset == "auto":
        asset = select_asset(
            release_assets(tag),
            python_version=args.python_version,
            target=target,
            stripped=True,
        )
    else:
        asset = asset_from_name(tag, args.pbs_asset)
    log(f"Selected {asset.name}")

    requirements = (
        None if args.skip_install or args.no_requirements else args.requirements.resolve()
    )
    mlx_vlm_source = (
        validate_mlx_vlm_source(args.mlx_vlm_source)
        if args.mlx_vlm_source and not args.skip_install
        else None
    )
    mlx_audio_source = (
        validate_mlx_audio_source(args.mlx_audio_source)
        if args.mlx_audio_source and not args.skip_install
        else None
    )
    signature = build_signature(
        asset=asset,
        python_version=args.python_version,
        pbs_release=tag,
        target=target,
        requirements=requirements,
        mlx_vlm_source=mlx_vlm_source,
        mlx_audio_source=mlx_audio_source,
        skip_install=args.skip_install,
    )

    if output.exists() and not args.force and has_valid_stamp(output, signature):
        log(f"Using existing stamped build at {output}")
        verify_distribution(output, expect_mlx_vlm=not args.skip_install)
        return

    if args.reuse_only:
        raise SystemExit(
            f"Cached Python runtime is missing or stale at {output}. "
            "Rebuild without NATIV_SKIP_PYTHON_RESOURCE_BUILD (or --reuse-only) "
            "to synchronize the runtime with this checkout."
        )

    if output.exists():
        shutil.rmtree(output)
    output.mkdir(parents=True, exist_ok=True)
    (output / "bin").mkdir(exist_ok=True)

    python_dir = install_python(asset, args.cache_dir.resolve(), output, force=True)
    python = python_executable(python_dir)

    if not args.skip_install:
        if requirements:
            install_requirements(
                python,
                requirements=requirements,
                mlx_vlm_source=mlx_vlm_source,
                mlx_audio_source=mlx_audio_source,
                extra_pip_args=args.pip_arg,
            )
        else:
            install_mlx_vlm(
                python,
                mlx_vlm_version=args.mlx_vlm_version,
                extra_pip_args=args.pip_arg,
            )
            if mlx_audio_source:
                install_local_mlx_audio(
                    python,
                    source=mlx_audio_source,
                    extra_pip_args=args.pip_arg,
                )
        if mlx_vlm_source:
            install_local_mlx_vlm(
                python,
                source=mlx_vlm_source,
                extra_pip_args=args.pip_arg,
            )
        install_studio(python, extra_pip_args=args.pip_arg)
        install_overlay(output, cache_dir=args.cache_dir.resolve())
        install_model_capabilities_manifest(output)

    launcher = write_or_build_launcher(output)
    verify_distribution(output, expect_mlx_vlm=not args.skip_install)
    write_stamp(output, signature)

    log(f"Built {output}")
    log(f"Launcher: {launcher}")


if __name__ == "__main__":
    main()
