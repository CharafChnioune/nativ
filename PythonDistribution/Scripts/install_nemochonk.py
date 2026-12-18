"""Install just the Mistral 5 loader from the pinned founder archive on mlx-vlm 0.8.4."""
from __future__ import annotations

import argparse
import hashlib
import io
import json
from pathlib import Path
import tarfile


MANIFEST = Path(__file__).resolve().parents[1] / "Patches" / "nemochonk.json"

# One-based lines in the hash-pinned release and PR. Each row gives the start
# and number of release lines to replace, then the first and last PR line.
# Avoid importing unrelated loader, quantizer, server or admission changes.
SPLICES = {
    "utils.py": (
        (1103, 0, 1084, 1093),  # Native Mistral 5 params.json
        (1163, 1, 1154, 1165),  # Tekken, with the original AutoProcessor fallback
    ),
    "prompt_utils.py": ((73, 0, 73, 73),),  # Image-first chat
    "speculative/drafters/__init__.py": (
        (19, 0, 19, 19),  # MTP registration
        (121, 2, 122, 124),  # Local load_config import
        (124, 2, 126, 126),  # Read native drafter config
    ),
    "speculative/drafters/mtp_split.py": (
        (29, 0, 29, 29),  # load_config import
        (216, 2, 217, 217),  # Prepare native MTP weights
        (331, 0, 331, 331),  # Register Mistral5MTPSplitter only
        (407, 5, 410, 413),  # Detect native params.json
    ),
}
NATIVE_DRAFTER_READS = {
    ("speculative/drafters/__init__.py", 124): "model_path",
    ("speculative/drafters/mtp_split.py", 216): "source_path",
    ("speculative/drafters/mtp_split.py", 407): "model_path",
}


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def splice(name: str, original: bytes, upstream: bytes) -> bytes:
    lines = original.splitlines(keepends=True)
    source = upstream.splitlines(keepends=True)
    for start, count, first, last in reversed(SPLICES[name]):
        region = slice(start - 1, start - 1 + count)
        replacement = source[first - 1:last]
        # Keep the release's exact config.json reads for existing drafters.
        folder = NATIVE_DRAFTER_READS.get((name, start))
        if folder:
            indent = b" " * (len(replacement[0]) - len(replacement[0].lstrip()))
            native = f'if ({folder} / "params.json").is_file() and not ({folder} / "config.json").exists():\n'
            replacement = [
                indent + native.encode(),
                *(b"    " + line for line in replacement),
                indent + b"else:\n",
                *(b"    " + line for line in lines[region]),
            ]
        lines[region] = replacement
    return b"".join(lines)


def manifest() -> dict:
    return json.loads(MANIFEST.read_text())


def package_path(site: Path, name: str) -> Path:
    path = site / "mlx_vlm" / name
    if Path(name).is_absolute() or path.resolve() != site.resolve() / "mlx_vlm" / name:
        raise ValueError(f"Unexpected symlink in mlx-vlm overlay: {path}")
    return path


def install(site: Path, archive: Path) -> None:
    pin = manifest()
    data = archive.read_bytes()
    if digest(data) != pin["source"]["sha256"]:
        raise ValueError(f"NemoChonk source archive checksum mismatch: {archive}")
    prefix = f"mlx-vlm-{pin['source']['commit']}/mlx_vlm/"
    changes = {}
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as source:
        for name, expected in pin["installed_sha256"].items():
            path = package_path(site, name)
            current = path.read_bytes() if path.exists() else None
            if current is not None and digest(current) == expected:
                continue
            if name in SPLICES:
                if current is None or digest(current) != pin["base_sha256"][name]:
                    raise ValueError(f"Unrecognized mlx-vlm {pin['version']} source: {name}")
            elif current is not None:
                raise ValueError(f"Refusing to overwrite an existing loader: {name}")
            member = source.getmember(prefix + name)
            if not member.isfile():
                raise ValueError(f"Expected regular source file: {name}")
            content = source.extractfile(member).read()
            if name in SPLICES:
                content = splice(name, current, content)
            if digest(content) != expected:
                raise ValueError(f"Unexpected NemoChonk overlay output: {name}")
            changes[path] = content
    # Validate every input and output before changing any installed files.
    for path, content in changes.items():
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content)
    verify(site)


def verify(site: Path) -> None:
    for name, expected in manifest()["installed_sha256"].items():
        path = package_path(site, name)
        if not path.is_file() or digest(path.read_bytes()) != expected:
            raise ValueError(f"Missing or changed NemoChonk runtime file: {name}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--site", type=Path, required=True)
    parser.add_argument("--archive", type=Path, required=True)
    args = parser.parse_args()
    install(args.site, args.archive)
