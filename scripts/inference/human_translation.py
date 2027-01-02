#!/usr/bin/env python3
"""Create private NL ↔ ES review sheets or score them offline. No capture, playback or configuration changes."""
import argparse
from collections import Counter
import hashlib
import json
import math
from pathlib import Path
import statistics
import sys

PAIRS = Path(__file__).with_name("nl-es.json").read_bytes()
IDS = tuple(p["id"] for p in json.loads(PAIRS)["pairs"])
DIGEST = hashlib.sha256(PAIRS).hexdigest()
PROFILES = ("m3_max_128gb", "m5_air_16gb")
MODES = ("direct", "fixed", "cascade")
DIRECTIONS = ("nl-es", "es-nl")
REQUIRED = {"warm": 100, "cold": 10}
IDENTITY = ("profile", "mode", "configuration")


def label(value):
    return isinstance(value, str) and value.strip() != "" and value == value.strip()


def template(profile, mode, configuration):
    metadata = dict(profile=profile, mode=mode, configuration=configuration)
    trials = []
    for direction in DIRECTIONS:
        for phase, count in REQUIRED.items():
            for i in range(count):
                review = None
                if phase == "warm" and i < len(IDS):
                    review = dict(reviewer=None, reference_checked=None, meaning_preserved=None,
                                  spoken_matches_caption=None, critical_errors=None)
                trials.append(dict(**metadata, direction=direction, phase=phase, fixture=IDS[i % len(IDS)],
                                   trial_id=None, recording_id=None, cold_start_id=None, source=None, consent=None,
                                   completed=None, includes_endpoint_and_playback=None, source_end_ms=None,
                                   first_audible_ms=None, review=review))
    return dict(schema_version=1, fixture_sha256=DIGEST, **metadata, trials=trials)


def timing(values, phase):
    result = dict(n=len(values), median_ms=None, p95_ms=None)
    if len(values) >= REQUIRED[phase]:
        result["median_ms"] = statistics.median(values)
        if phase == "warm":
            result["p95_ms"] = sorted(values)[math.ceil(.95 * len(values)) - 1]
    return result


def timestamp(value):
    return type(value) in (float, int) and 0 <= value < 1e15 and math.isfinite(value)


def review_direction(trials):
    reasons = Counter()
    meanings = {}
    critical = 0
    times = {phase: [] for phase in REQUIRED}
    for trial in trials:
        fixture, phase = trial.get("fixture"), trial.get("phase")
        if fixture not in IDS or phase not in tuple(REQUIRED):
            reasons["unknown_fixture_or_phase"] += 1
            continue
        if trial.get("source") != "human" or trial.get("consent") is not True:
            reasons["missing_human_or_consent"] += 1
            continue
        if trial.get("completed") is not True:
            reasons["failed_or_incomplete"] += 1
            continue
        start, end = trial.get("source_end_ms"), trial.get("first_audible_ms")
        if (trial.get("includes_endpoint_and_playback") is not True
                or not timestamp(start) or not timestamp(end) or end <= start):
            reasons["missing_acoustic_timing"] += 1
        else:
            times[phase].append(end - start)
        review = trial.get("review")
        if review is None:
            continue
        if (not isinstance(review, dict) or not label(review.get("reviewer"))
                or review.get("reference_checked") is not True
                or type(review.get("meaning_preserved")) is not bool
                or type(review.get("spoken_matches_caption")) is not bool
                or not isinstance(review.get("critical_errors"), list)):
            reasons["incomplete_review"] += 1
            continue
        critical += len(review["critical_errors"])
        if not review["spoken_matches_caption"]:
            reasons["caption_mismatch"] += 1
        # A later successful retry cannot erase a failed review or increase the sample size.
        meanings[fixture] = meanings.get(fixture, True) and review["meaning_preserved"]
    if critical:
        reasons["critical_errors"] = critical
    if len(meanings) < 30:
        reasons["missing_distinct_reviews"] = 30 - len(meanings)
    meaning_rate = sum(meanings.values()) / len(meanings) if meanings else None
    if meaning_rate is not None and meaning_rate < .90:
        reasons["low_meaning_preservation"] = 1
    stats = {phase: timing(values, phase) for phase, values in times.items()}
    for phase, minimum in REQUIRED.items():
        if stats[phase]["n"] < minimum:
            reasons[f"missing_{phase}"] = minimum - stats[phase]["n"]
    warm = stats["warm"]
    if warm["median_ms"] is not None and (warm["median_ms"] > 800 or warm["p95_ms"] > 1500):
        reasons["warm_latency_exceeded"] = 1
    return dict(passed=not reasons, attempts=len(trials), distinct_reviewed=len(meanings),
                meaning_preserved=meaning_rate, critical_errors=critical if meanings else None,
                reasons=dict(reasons), **stats)


def score(sheet):
    if (not isinstance(sheet, dict) or type(sheet.get("schema_version")) is not int or sheet["schema_version"] != 1
            or sheet.get("fixture_sha256") != DIGEST or sheet.get("profile") not in PROFILES
            or sheet.get("mode") not in MODES or not label(sheet.get("configuration"))
            or not isinstance(sheet.get("trials"), list)):
        raise ValueError("Invalid sheet identity, fixture revision or trials")
    groups = {direction: [] for direction in DIRECTIONS}
    recordings, trials, starts = {}, set(), set()
    invalid = Counter()
    for trial in sheet["trials"]:
        if (not isinstance(trial, dict) or trial.get("direction") not in DIRECTIONS
                or any(trial.get(k) != sheet[k] for k in IDENTITY)):
            invalid["mixed_or_unknown_evidence"] += 1
            continue
        take, recording = trial.get("trial_id"), trial.get("recording_id")
        if not label(take) or take in trials or not label(recording):
            invalid["missing_or_duplicate_identity"] += 1
            continue
        trials.add(take)
        key = (trial["direction"], trial.get("fixture"))
        if recordings.setdefault(recording, key) != key:
            invalid["recording_relabelled"] += 1
            continue
        start = trial.get("cold_start_id")
        if trial.get("phase") == "cold":
            if not label(start) or start in starts:
                invalid["missing_or_duplicate_restart"] += 1
                continue
            starts.add(start)
        elif start is not None:
            invalid["unexpected_restart"] += 1
            continue
        groups[trial["direction"]].append(trial)
    results = {direction: review_direction(rows) for direction, rows in groups.items()}
    passed = not invalid and all(result["passed"] for result in results.values())
    return dict(schema_version=1, fixture_sha256=DIGEST, **{k: sheet[k] for k in IDENTITY},
                status="thresholds_met" if passed else "unqualified", invalid=dict(invalid), directions=results)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    create = commands.add_parser("template")
    create.add_argument("--profile", choices=PROFILES, required=True)
    create.add_argument("--mode", choices=MODES, required=True)
    create.add_argument("--configuration", required=True, help="Anonymous device, build and model configuration ID")
    commands.add_parser("score").add_argument("sheet", type=Path)
    args = parser.parse_args()
    if args.action == "template":
        if not label(args.configuration):
            parser.error("Use a nonempty configuration ID without surrounding whitespace")
        result = template(args.profile, args.mode, args.configuration)
    else:
        try:
            result = score(json.loads(args.sheet.read_bytes()))
        except (ValueError, OSError):
            parser.error("Could not read the sheet or verify its schema and fixture revision")
    print(json.dumps(result, indent=2, allow_nan=False))
    return int(result.get("status") == "unqualified")


if __name__ == "__main__":
    sys.exit(main())
