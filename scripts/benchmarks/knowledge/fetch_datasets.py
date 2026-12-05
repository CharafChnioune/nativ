#!/usr/bin/env python3
"""Fetch the retrieval test sets for the Knowledge model measurement.

usage: fetch_datasets.py DATA_DIR

Writes DATA_DIR/scifact-en and DATA_DIR/scifact-nl in BEIR layout (corpus.jsonl, queries.jsonl,
qrels.tsv), limited to the same 2,000 documents: every document a test question needs plus a
fixed set of others. Run it with the app's bundled Python (it has pyarrow and huggingface_hub).
"""
from __future__ import annotations

import hashlib
import json
import sys
from pathlib import Path

from huggingface_hub import hf_hub_download

SUBSET = 2000


def fetch(repo: str, name: str) -> Path:
    return Path(hf_hub_download(repo, name, repo_type="dataset", token=False))


def read_jsonl(path: Path) -> list[dict]:
    return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]


def read_parquet(path: Path) -> list[dict]:
    import pyarrow.parquet as parquet

    return parquet.read_table(path).to_pylist()


def read_qrels(path: Path) -> list[tuple[str, str]]:
    rows = [line.split("\t") for line in path.read_text(encoding="utf-8").splitlines()[1:] if line.strip()]
    return [(query, document) for query, document, score in rows if int(score) > 0]


def write(directory: Path, corpus: list[dict], queries: list[dict], qrels: list[tuple[str, str]]) -> None:
    directory.mkdir(parents=True, exist_ok=True)
    as_lines = lambda rows: "".join(json.dumps(row, ensure_ascii=False) + "\n" for row in rows)
    (directory / "corpus.jsonl").write_text(as_lines(corpus), encoding="utf-8")
    (directory / "queries.jsonl").write_text(as_lines(queries), encoding="utf-8")
    (directory / "qrels.tsv").write_text("".join(f"{q}\t{d}\n" for q, d in qrels), encoding="utf-8")


def main() -> None:
    data = Path(sys.argv[1])
    qrels = read_qrels(fetch("BeIR/scifact-qrels", "test.tsv"))
    wanted_queries = {query for query, _ in qrels}
    needed = {document for _, document in qrels}

    english = {str(row["_id"]): row for row in read_parquet(fetch("BeIR/scifact", "corpus/corpus-00000-of-00001.parquet"))}
    dutch = {str(row["_id"]): row for row in read_jsonl(fetch("clips/beir-nl-scifact", "corpus.jsonl"))}
    shared = sorted(set(english) & set(dutch))
    # A fixed pseudo-random order, so every model is measured against the same distractors.
    others = sorted((i for i in shared if i not in needed), key=lambda i: hashlib.sha256(i.encode()).hexdigest())
    keep = sorted(needed & set(shared)) + others[: SUBSET - len(needed & set(shared))]

    def rows(corpus: dict) -> list[dict]:
        return [{"_id": i, "title": corpus[i].get("title") or "", "text": corpus[i]["text"]} for i in keep]

    def queries(source: list[dict]) -> list[dict]:
        return [{"_id": str(q["_id"]), "text": q["text"]} for q in source if str(q["_id"]) in wanted_queries]

    kept = set(keep)
    qrels = [(q, d) for q, d in qrels if d in kept]
    write(data / "scifact-en", rows(english),
          queries(read_parquet(fetch("BeIR/scifact", "queries/queries-00000-of-00001.parquet"))), qrels)
    write(data / "scifact-nl", rows(dutch), queries(read_jsonl(fetch("clips/beir-nl-scifact", "queries.jsonl"))), qrels)
    print(f"{len(keep)} documents, {len(wanted_queries)} questions, {len(qrels)} relevance pairs in {data}")


if __name__ == "__main__":
    main()
