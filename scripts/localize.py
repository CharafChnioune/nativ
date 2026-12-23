#!/usr/bin/env python3
"""Maintain the fork's String Catalog (Sources/Nativ/Resources/Localizable.xcstrings).
With --phone: the iPhone app's (Sources/AmsiLabPhone/Localizable.xcstrings).

English source text is the key. The Swift compiler extracts the text it can see and
`sync` merges it into the catalog. Text it cannot see (an enum raw value, a title from a
manifest, a status from the server) gets a manual key with `add`; the app looks such text
up where it is shown (`String.uiLocalized`).

  sync               merge strings from the last build's .stringsdata into the catalog
  missing [--lang]   print untranslated keys as a JSON object {key: ""}
  apply FILE         store {key: translation} from a JSON file for --lang
  add FILE           like apply, for keys that are not in the catalog yet (manual keys)
  stats [--lang]     print how many keys are translated

A translation is a string, or the plural forms {"one": "%lld model", "other": "%lld models"}.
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


def unit(text: str) -> dict:
    return {"stringUnit": {"state": "translated", "value": text}}


def apply(catalog: dict, translations: dict, language: str) -> list[str]:
    """Returns the rejected keys; a rejected key keeps its previous state."""
    rejected = []
    for key, value in translations.items():
        entry = catalog["strings"].get(key)
        plural = isinstance(value, dict)
        forms = list(value.values()) if plural else [value]
        if entry is None or (plural and "other" not in value) or not all(
                isinstance(text, str) and text.strip() and specifiers(key) == specifiers(text) for text in forms):
            rejected.append(key)
            continue
        entry.setdefault("localizations", {})[language] = (
            {"variations": {"plural": {form: unit(text) for form, text in value.items()}}} if plural else unit(value))
    return rejected


def add(catalog: dict, translations: dict, language: str) -> tuple[list[str], list[str]]:
    """Creates manual keys for text the compiler cannot see and translates them.

    Returns the rejected keys and the keys that exist already; neither is changed."""
    present = sorted(key for key in translations if key in catalog["strings"])
    new = {key: value for key, value in translations.items() if key not in catalog["strings"]}
    for key in new:
        catalog["strings"][key] = {"extractionState": "manual"}
    rejected = apply(catalog, new, language)
    for key in rejected:
        del catalog["strings"][key]
    return rejected, present


def sync() -> None:
    data = sorted(str(path) for path in INTERMEDIATES.glob("*/*.build/Objects-normal/*/*.stringsdata"))
    if not data:
        raise SystemExit("No .stringsdata found. Build the app first (make xcode-build).")
    subprocess.run(["xcrun", "xcstringstool", "sync", str(CATALOG), "--stringsdata", *data], check=True)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=["sync", "missing", "apply", "add", "stats"])
    parser.add_argument("file", nargs="?", type=Path)
    parser.add_argument("--lang", default="nl")
    parser.add_argument("--phone", action="store_true", help="the iPhone app's catalog (Sources/AmsiLabPhone)")
    args = parser.parse_args()
    if args.phone:
        global CATALOG, INTERMEDIATES
        CATALOG = ROOT / "Sources/AmsiLabPhone/Localizable.xcstrings"
        INTERMEDIATES = ROOT / "build/PhoneDerivedData/Build/Intermediates.noindex/AmsiLabPhone.build"
    if args.command == "sync":
        sync()
        return
    catalog = load(CATALOG)
    if args.command == "missing":
        json.dump(missing(catalog, args.lang), sys.stdout, indent=1, ensure_ascii=False)
        print()
    elif args.command == "stats":
        keys = [key for key, entry in catalog["strings"].items() if key.strip() and translatable(entry)]
        done = sum(is_translated(catalog["strings"][key], args.lang) for key in keys)
        print(f"{args.lang}: {done} of {len(keys)} strings translated")
    else:
        if args.file is None:
            parser.error(f"{args.command} needs a JSON file")
        translations = json.loads(args.file.read_text(encoding="utf-8"))
        if args.command == "add":
            rejected, present = add(catalog, translations, args.lang)
            for key in present:
                print(f"Already in the catalog, not changed: {key!r}", file=sys.stderr)
        else:
            rejected = apply(catalog, translations, args.lang)
        save(catalog, CATALOG)
        if rejected:
            print(f"Rejected {len(rejected)} entries (unknown key, empty text or changed format arguments):",
                  file=sys.stderr)
            for key in rejected:
                print(f"  {key!r}", file=sys.stderr)
            raise SystemExit(1)


if __name__ == "__main__":
    main()
