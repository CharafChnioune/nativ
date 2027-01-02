# Human evaluation of Dutch ↔ Spanish speech translation

**No human results have been collected in this template.** [The 30 pairs](../../../scripts/inference/nl-es.json) supply 30 Dutch and 30 Spanish source texts. Names and situations are fictional. Each opposite-language line is a draft reference. Have a bilingual reviewer check both versions before use. The [offline scorer](../../../scripts/inference/human_translation.py) uses the Python standard library. It never records, plays, downloads or uploads audio, starts an inference engine or changes app defaults.

## Prepare a private sheet

Create one sheet per physical Mac, mode and exact configuration. Use `m3_max_128gb` or `m5_air_16gb` and `direct` (Fast), `fixed` (Fixed voice) or `cascade` (an instrumented ASR → MT → TTS experiment). A mode label alone cannot establish that the route exists in the installed app.

From the repository root, create a new private folder **outside Git** and keep the path printed below. Choose a nonidentifying configuration ID that refers to a private run log. Record the device alias, OS and app build, engine versions, checkpoint hashes and precision, prompt, voice, input/output route, language settings and acoustic setup there. Create a fresh sheet if any change.

```sh
umask 077
private=$(mktemp -d "$HOME/translation-review.XXXXXXXX")
printf '%s\n' "$private"
python3 -I -B scripts/inference/human_translation.py template \
  --profile m3_max_128gb --mode direct --configuration lab-a-build-01 \
  > "$private/review.json"
```

The blank sheet has 220 slots. It covers both directions, 100 warm turns and 10 process-cold starts per direction. The first 30 warm slots per direction include review forms. Each fixture ID selects the source side indicated by `direction`. Timing repeats may reuse a recording of that same source. They never increase the number of distinct reviewed utterances. Randomize the order of presentation, keeping the labels with each observation.

## Record and review

1. Obtain informed consent before collecting any speech. Keep recordings, consent records, reviewer identities, per-turn measurements and logs local and outside Git. Use only anonymous identifiers on the sheet. Include speakers with different accents and realistic pauses. Record code switches as written. Log noise and interruption conditions when actually tested. A synthetic voice cannot supply these observations.
2. Use a single calibrated time base for the last sound of the source utterance and the first audible translated speech at the listener’s output. Measure both acoustically, including the actual endpoint detector, processing, transport, buffering and playback. Exclude tones and unvoiced lead-in silence. Timestamping an API commit or the first returned PCM buffer omits part of this interval. If the route cannot be measured acoustically, leave the timing unavailable. Overlapping simultaneous interpretation requires a separate alignment protocol.
3. For each cold turn, start a fresh process and record its unique `cold_start_id`. Keep file-cache conditions and readiness time in the run log. For warm turns, keep the same loaded configuration and leave `cold_start_id` null. Use fresh `trial_id` values across the whole sheet. Use one `recording_id` per actual source recording. Never relabel a recording for another prompt or direction.
4. Fill `source` with `human` for actual human input. Set `consent`, `completed` and `includes_endpoint_and_playback` to the observed booleans. Fill `source_end_ms` and `first_audible_ms` in milliseconds on the same clock. Retain every attempted trial, including timeouts and missing speech. Mark failures with `completed` false. Extra attempts need new rows and unique IDs. A failure prevents this sheet from passing.
5. A bilingual reviewer listens to the original and generated speech and compares them with the committed caption. Set `reviewer` to a pseudonymous ID and `reference_checked` to true after verifying the reference. Judge whether the spoken answer preserves the source meaning, including intent, qualifications, corrections, omissions and invented claims. Mark `meaning_preserved` and `spoken_matches_caption` independently. Valid paraphrases are acceptable. A caption contradiction blocks acceptance.
6. Record an explicit list in `critical_errors`. Use short labels such as `number`, `time`, `date`, `unit`, `negation`, `person`, `wrong_language` or `invented_fact` for meaning-changing mistakes. Use `[]` only after review finds none. For timing-only repetitions leave `review` null. If another review exists, retain it. Any critical error counts and the least favorable meaning judgment for the same fixture applies.

## Score the evidence

```sh
python3 -I -B scripts/inference/human_translation.py score "$private/review.json" \
  > "$private/summary.json"
```

The [selection criteria](landscape.md) apply **independently to each direction**. Both directions must meet every threshold on the same Mac, mode and configuration.

| Evidence | Required result |
| --- | --- |
| Distinct reviewed human utterances | At least 30 per direction, with recording IDs tied to their original fixture and direction |
| Meaning preserved | At least 90%, or 27 of 30, with zero critical errors and no caption mismatch |
| Warm audible delay | At least 100 successful acoustic timings, median ≤800 ms and nearest-rank p95 ≤1,500 ms |
| Cold observations | At least 10 independent process starts per direction, with their own median. Cold timings never enter the warm percentiles. |

The scorer returns 0 for `thresholds_met`, 1 for `unqualified` and 2 for invalid input or invocation. Missing evidence, duplicate trial or restart IDs, mixed configurations and unconsented, synthetic or failed turns block acceptance. A missing estimate stays null. The report retains aggregate counts and reason codes. A changed fixture file invalidates its old sheets through the fixture digest.

The scorer checks declarations and cannot authenticate recordings, consent, clocks or reviewer judgments. Inspect the private evidence before relying on a result. The [synthetic helper probe](workloads.md#reproduce-the-synthetic-translate-comparison) and automated unit tests supply no human observations. Passing these thresholds still leaves endurance, cancellation, route changes, voice acceptability and application compatibility to verify separately. No score enables a provider.
