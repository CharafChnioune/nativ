#!/usr/bin/env python3
"""Maintain the fork's String Catalog (Sources/Nativ/Resources/Localizable.xcstrings).

English source text is the key. Upstream code is never edited for translation:
the Swift compiler extracts its strings and this tool merges them into the catalog.

  sync               merge strings from the last build's .stringsdata into the catalog
  missing [--lang]   print untranslated keys as a JSON object {key: ""}
  apply FILE         store {key: translation} from a JSON file for --lang
  stats [--lang]     print how many keys are translated
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CATALOG = ROOT / "Sources/Nativ/Resources/Localizable.xcstrings"
INTERMEDIATES = ROOT / "build/NativDevelopmentDerivedData/Build/Intermediates.noindex/Nativ.build"
# printf-style arguments a translation must keep exactly; a mismatch can crash at runtime.
SPECIFIER = re.compile(r"%(?:\d+\$)?(?:lld|llu|ld|lu|lf|d|u|f|@|s)")


def load(path: Path = CATALOG) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def save(catalog: dict, path: Path = CATALOG) -> None:
    text = json.dumps(catalog, indent=2, ensure_ascii=False, separators=(",", " : "), sort_keys=True)
    path.write_text(text + "\n", encoding="utf-8")


def specifiers(text: str) -> list[str]:
    """Positional arguments may be reordered; unnumbered ones may not."""
    found = SPECIFIER.findall(text)
    return sorted(found) if all("$" in item for item in found) else found


def translatable(entry: dict) -> bool:
    return entry.get("shouldTranslate", True) and entry.get("extractionState") != "stale"


def is_translated(entry: dict, language: str) -> bool:
    localization = entry.get("localizations", {}).get(language, {})
    unit = localization.get("stringUnit")
    return bool(localization.get("variations")) or bool(unit and unit.get("state") == "translated")


def missing(catalog: dict, language: str) -> dict[str, str]:
    return {key: "" for key, entry in sorted(catalog["strings"].items())
            if key.strip() and translatable(entry) and not is_translated(entry, language)}


def apply(catalog: dict, translations: dict[str, str], language: str) -> list[str]:
    """Returns the rejected keys; a rejected key keeps its previous state."""
    rejected = []
    for key, value in translations.items():
        entry = catalog["strings"].get(key)
        if entry is None or not isinstance(value, str) or not value.strip() \
                or specifiers(key) != specifiers(value):
            rejected.append(key)
            continue
        entry.setdefault("localizations", {})[language] = {
            "stringUnit": {"state": "translated", "value": value}}
    return rejected


def sync() -> None:
    data = sorted(str(path) for path in INTERMEDIATES.glob("*/Nativ.build/Objects-normal/*/*.stringsdata"))
    if not data:
        raise SystemExit("No .stringsdata found. Build the app first (make xcode-build).")
    subprocess.run(["xcrun", "xcstringstool", "sync", str(CATALOG), "--stringsdata", *data], check=True)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=["sync", "missing", "apply", "stats"])
    parser.add_argument("file", nargs="?", type=Path)
    parser.add_argument("--lang", default="nl")
    args = parser.parse_args()
    if args.command == "sync":
        sync()
        return
    catalog = load()
    if args.command == "missing":
        json.dump(missing(catalog, args.lang), sys.stdout, indent=1, ensure_ascii=False)
        print()
    elif args.command == "stats":
        keys = [key for key, entry in catalog["strings"].items() if key.strip() and translatable(entry)]
        done = sum(is_translated(catalog["strings"][key], args.lang) for key in keys)
        print(f"{args.lang}: {done} of {len(keys)} strings translated")
    else:
        if args.file is None:
            parser.error("apply needs a JSON file")
        rejected = apply(catalog, json.loads(args.file.read_text(encoding="utf-8")), args.lang)
        save(catalog)
        if rejected:
            print(f"Rejected {len(rejected)} entries (unknown key, empty text or changed format arguments):",
                  file=sys.stderr)
            for key in rejected:
                print(f"  {key!r}", file=sys.stderr)
            raise SystemExit(1)


if __name__ == "__main__":
    main()
