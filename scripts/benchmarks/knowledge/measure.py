#!/usr/bin/env python3
"""Measure an embedding model, and optionally a reranker, for the Knowledge feature.

usage: measure.py --server URL --model PATH --profile NAME --data DIR --out FILE --cache DIR
                  [--label NAME] [--stages text,photos,keywords,rerank] [--photos DIR]
                  [--reranker PATH] [--rerank-queries N] [--rerank-depth N] [--rerank-sets nl,nl-en]

It talks to a running Nativ model server and reports, for English, Dutch and Dutch-to-English
retrieval: nDCG@10 and recall@5 for vector search, word search, both fused, and fused plus
reranking; indexing speed; and server memory. The photos stage scores picture retrieval.
Vectors are kept in --cache, so the rerank stage can run later without embedding again, and the
result file is written after every stage.
The prompt formats in PROFILES must stay identical to KnowledgeEmbeddingProfile.swift.
"""
from __future__ import annotations

import argparse
import base64
import json
import math
import re
import sqlite3
import statistics
import subprocess
import time
import urllib.error
import urllib.request
from pathlib import Path
from urllib.parse import urlparse

import numpy as np

QWEN_VL = "<|im_start|>system\n{instruction}<|im_end|>\n<|im_start|>user\n{}<|im_end|>\n<|im_start|>assistant\n"
WEB_SEARCH = "Given a web search query, retrieve relevant passages that answer the query"
PROFILES = {
    "qwen3-vl": {
        "query": QWEN_VL.replace("{instruction}", "Retrieve images or text relevant to the user's query."),
        "document": QWEN_VL.replace("{instruction}", "Represent the user's input."),
        "images": True, "dims": 1024,
        # Which query wording finds pictures best is measured, not assumed.
        "image_queries": {
            "template": None, "bare": "{}", "photo": "a photo of {}",
            "default": QWEN_VL.replace("{instruction}", "Represent the user's input."),
            "default_photo": QWEN_VL.replace("{instruction}", "Represent the user's input.").replace("{}", "a photo of {}"),
            "find": QWEN_VL.replace("{instruction}", "Find an image that matches the given text.")}},
    "qwen3": {"query": f"Instruct: {WEB_SEARCH}\nQuery:{{}}", "document": "{}", "dims": 1024},
    "harrier": {"query": f"Instruct: {WEB_SEARCH}\nQuery: {{}}", "document": "{}"},
    # Query wording from the model's own configuration; the "- " before a passage is its documented workaround.
    "octen": {"query": f"Instruct: {WEB_SEARCH}\nQuery:{{}}", "document": "- {}"},
    "nemotron": {"query": "query: {}", "document": "passage: {}"},
    "mistral": {"query": "{}", "document": None, "images": True},
    "bare": {"query": "{}", "document": "{}"},
}
DOCUMENT_CHARACTERS = 1600  # the chunker's hard maximum
PHOTO_QUERIES = {
    "adelaar": {"Eagle"}, "gitaar": {"Guitar"}, "een zebra": {"Zebra"}, "sneeuwvlok": {"Snowflake"},
    "een vogel": {"Eagle", "Owl", "Parrot", "Penguin"}, "bird": {"Eagle", "Owl", "Parrot", "Penguin"},
    "muziekinstrument": {"Guitar", "Piano", "Violin", "Drum"}, "musical instrument": {"Guitar", "Piano", "Violin", "Drum"},
    "iets om muziek mee te maken": {"Guitar", "Piano", "Violin", "Drum"},
    "bloem": {"Sunflower", "Red Rose"}, "flowers": {"Sunflower", "Red Rose"},
    "een bal": {"Basketball", "Golf", "Tennis", "Soccer"}, "a ball used in sports": {"Basketball", "Golf", "Tennis", "Soccer"},
    "een dier": {"Eagle", "Owl", "Parrot", "Penguin", "Zebra"}, "plant": {"Cactus", "Leaf", "Sunflower", "Red Rose"},
    "het weer": {"Lightning", "Snowflake"}, "de ruimte": {"Earth"},
    "kwantumfysica": set(), "raceauto": set(), "een kat op de bank": set(), "factuur": set(), "programmeercode": set(),
}


def post(server: str, path: str, body: dict, timeout: float = 900) -> dict:
    request = urllib.request.Request(server + path, json.dumps(body).encode(), {"Content-Type": "application/json"})
    for attempt in range(6):
        try:
            with urllib.request.urlopen(request, timeout=timeout) as response:
                return json.load(response)
        except urllib.error.HTTPError as error:
            if error.code != 409 or attempt == 5:  # 409: another process holds the compute lease
                raise RuntimeError(f"{path} failed with HTTP {error.code}: {error.read().decode()[:400]}") from error
            time.sleep(2 ** attempt)
    raise AssertionError("unreachable")


def fill(template: str, text: str) -> str:
    # Message text must not be able to open or close a template token.
    return template.replace("{}", text.replace("<|", "< |"))


class Embedder:
    def __init__(self, server: str, model: str, profile: dict):
        self.server, self.model, self.profile = server, model, profile

    def raw(self, items: list) -> np.ndarray:
        data = post(self.server, "/v1/embeddings", {"model": self.model, "input": items, "encoding_format": "base64"})["data"]
        rows = [np.frombuffer(base64.b64decode(row["embedding"]), dtype="<f4") for row in sorted(data, key=lambda r: r["index"])]
        return np.stack(rows).astype(np.float32)

    def texts(self, texts: list[str], kind: str, batch: int = 16) -> np.ndarray:
        template = self.profile[kind]
        parts = [self.raw([fill(template, text) for text in texts[start:start + batch]]) for start in range(0, len(texts), batch)]
        return normalise(np.concatenate(parts))

    def images(self, paths: list[Path]) -> np.ndarray:
        def item(path: Path) -> dict:
            url = "data:image/jpeg;base64," + base64.b64encode(path.read_bytes()).decode()
            return {"type": "image_url", "image_url": {"url": url}}
        return normalise(np.concatenate([self.raw([item(path)]) for path in paths]))


def normalise(matrix: np.ndarray) -> np.ndarray:
    return matrix / np.maximum(np.linalg.norm(matrix, axis=1, keepdims=True), 1e-12)


def cached(args, name: str, make) -> np.ndarray:
    path = args.cache / f"{args.label}-{name}.npy"
    if path.exists():
        return np.load(path)
    matrix = make()
    args.cache.mkdir(parents=True, exist_ok=True)
    np.save(path, matrix)
    return matrix


def save(args, result: dict) -> None:
    evidence = json.loads(args.out.read_text()) if args.out.exists() else {}
    evidence.setdefault(args.label, {}).update(result)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(evidence, indent=1, sort_keys=True) + "\n")


def read_set(directory: Path) -> tuple[list[dict], list[dict], dict[str, set[str]]]:
    lines = lambda name: [json.loads(line) for line in (directory / name).read_text(encoding="utf-8").splitlines()]
    relevant: dict[str, set[str]] = {}
    for line in (directory / "qrels.tsv").read_text().splitlines():
        query, document = line.split("\t")
        relevant.setdefault(query, set()).add(document)
    return lines("corpus.jsonl"), lines("queries.jsonl"), relevant


def document_text(row: dict) -> str:
    return (row["title"] + "\n" + row["text"]).strip()[:DOCUMENT_CHARACTERS]


def score(rankings: dict[str, list[str]], relevant: dict[str, set[str]]) -> dict:
    ndcg, recall = [], []
    for query, ranked in rankings.items():
        wanted = relevant.get(query, set())
        if not wanted:
            continue
        gain = sum(1 / math.log2(rank + 2) for rank, document in enumerate(ranked[:10]) if document in wanted)
        ideal = sum(1 / math.log2(rank + 2) for rank in range(min(len(wanted), 10)))
        ndcg.append(gain / ideal)
        recall.append(len(wanted & set(ranked[:5])) / len(wanted))
    return {"ndcg@10": round(100 * statistics.mean(ndcg), 2), "recall@5": round(100 * statistics.mean(recall), 2), "queries": len(ndcg)}


def dense(queries: np.ndarray, documents: np.ndarray, ids: list[str], top: int = 50) -> list[list[str]]:
    scores = queries @ documents.T
    order = np.argsort(-scores, axis=1)[:, :top]
    return [[ids[index] for index in row] for row in order]


def cut(matrix: np.ndarray, dims: int) -> np.ndarray:
    return normalise(matrix[:, :dims])


def fts_expression(query: str) -> str | None:
    tokens = [token for token in re.findall(r"[^\W_]+", query.lower()) if len(token) >= 2][:24]
    return " OR ".join(f'"{token}"' + ("*" if len(token) >= 5 else "") for token in tokens) or None


def lexical(corpus: list[dict], queries: list[dict], top: int = 50) -> list[list[str]]:
    database = sqlite3.connect(":memory:")
    database.execute("CREATE VIRTUAL TABLE docs USING fts5(id UNINDEXED, header, text, tokenize='unicode61 remove_diacritics 2')")
    database.executemany("INSERT INTO docs VALUES (?,?,?)", [(row["_id"], row["title"], row["text"][:DOCUMENT_CHARACTERS]) for row in corpus])
    result = []
    for query in queries:
        expression = fts_expression(query["text"])
        rows = database.execute("SELECT id FROM docs WHERE docs MATCH ? ORDER BY bm25(docs, 0, 0.5, 1.0) LIMIT ?",
                                (expression, top)).fetchall() if expression else []
        result.append([row[0] for row in rows])
    return result


def fuse(lists: list[list[str]], weights: list[float] | None = None, k: int = 60) -> list[str]:
    scores: dict[str, float] = {}
    for ranked, weight in zip(lists, weights or [1.0] * len(lists)):
        for rank, document in enumerate(ranked):
            scores[document] = scores.get(document, 0.0) + weight / (k + rank + 1)
    return sorted(scores, key=lambda document: (-scores[document], document))


def rerank_scores(server: str, model: str, query: str, candidates: list[str], texts: dict[str, str]) -> list[float]:
    response = post(server, "/v1/rerank", {"model": model, "query": query, "documents": [texts[c] for c in candidates]})
    scores = [0.0] * len(candidates)
    for row in response["results"]:
        scores[row["index"]] = float(row["relevance_score"])
    return scores


def server_memory_gb(server: str) -> float | None:
    port = urlparse(server).port
    pids = subprocess.run(["lsof", "-ti", f"tcp:{port}", "-sTCP:LISTEN"], capture_output=True, text=True).stdout.split()
    if not pids:
        return None
    summary = subprocess.run(["vmmap", "--summary", pids[0]], capture_output=True, text=True).stdout
    match = re.search(r"Physical footprint:\s+([\d.]+)([KMG])", summary)
    return round(float(match.group(1)) * {"K": 1e-6, "M": 1e-3, "G": 1}[match.group(2)], 2) if match else None


def load_sets(args):
    english_docs, english_queries, relevant = read_set(args.data / "scifact-en")
    dutch_docs, dutch_queries, _ = read_set(args.data / "scifact-nl")
    ids = [row["_id"] for row in english_docs]
    query_ids = [row["_id"] for row in english_queries]
    assert ids == [row["_id"] for row in dutch_docs] and query_ids == [row["_id"] for row in dutch_queries]
    return english_docs, dutch_docs, english_queries, dutch_queries, relevant, ids, query_ids


def text_vectors(args, embedder: Embedder, result: dict | None = None):
    english_docs, dutch_docs, english_queries, dutch_queries, *_ = load_sets(args)

    def english_documents() -> np.ndarray:
        started = time.time()
        matrix = embedder.texts([document_text(row) for row in english_docs], "document")
        if result is not None:
            result["documents_per_second"] = round(len(english_docs) / (time.time() - started), 1)
            result["memory_gb_embedder"] = server_memory_gb(args.server)
        return matrix

    def english_questions() -> np.ndarray:
        started = time.time()
        matrix = embedder.texts([row["text"] for row in english_queries], "query")
        if result is not None:
            result["query_seconds"] = round((time.time() - started) / len(english_queries), 3)
        return matrix

    return (cached(args, "docs-en", english_documents),
            cached(args, "docs-nl", lambda: embedder.texts([document_text(row) for row in dutch_docs], "document")),
            cached(args, "queries-en", english_questions),
            cached(args, "queries-nl", lambda: embedder.texts([row["text"] for row in dutch_queries], "query")))


def language_pairs(args, vectors):
    english_docs, dutch_docs, english_queries, dutch_queries, *_ = load_sets(args)
    english, dutch, english_q, dutch_q = vectors
    return {"en": (english_q, english, english_docs, english_queries), "nl": (dutch_q, dutch, dutch_docs, dutch_queries),
            "nl-en": (dutch_q, english, english_docs, dutch_queries)}


def measure_text(args, embedder: Embedder, result: dict) -> None:
    *_, english_queries, _, relevant, ids, query_ids = load_sets(args)

    # Sanity gates before any other number.
    tail_a = "Lorem ipsum dolor sit amet. " * 105 + "The meeting is on Tuesday in Amsterdam about the budget."
    tail_b = "Lorem ipsum dolor sit amet. " * 105 + "Penguins live in the southern hemisphere and cannot fly."
    pair = embedder.texts([tail_a, tail_b], "document")
    result["gate_long_text_cosine"] = round(float(pair[0] @ pair[1]), 4)  # 1.0 would mean the tail is ignored

    vectors = text_vectors(args, embedder, result)
    english, _, english_q, _ = vectors
    result["dimensions"] = int(english.shape[1])
    sample = slice(0, 60)
    bare = Embedder(args.server, args.model, PROFILES["bare"]).texts([row["text"] for row in english_queries[sample]], "query")
    gate = lambda matrix: score(dict(zip(query_ids[sample], dense(matrix, english, ids))), relevant)["ndcg@10"]
    result["gate_template_vs_bare_ndcg"] = [gate(english_q[sample]), gate(bare)]

    settings = {"full": lambda m: m}
    for size in (1024, 512):
        if english.shape[1] > size:
            settings[str(size)] = lambda m, size=size: cut(m, size)
    for name, (query_vectors, document_vectors, docs, queries) in language_pairs(args, vectors).items():
        words = lexical(docs, queries)
        entry: dict = {"lexical": score(dict(zip(query_ids, words)), relevant)}
        for label, transform in settings.items():
            ranked = dense(transform(query_vectors), transform(document_vectors), ids)
            entry[f"dense_{label}"] = score(dict(zip(query_ids, ranked)), relevant)
            for weight in (1.0, 0.5, 0.25):  # how much word search counts next to vector search
                entry[f"fused_{label}_words{weight}"] = score(
                    {q: fuse([v, w], [1.0, weight]) for q, v, w in zip(query_ids, ranked, words)}, relevant)
        result[name] = entry
        print(name, json.dumps(entry), flush=True)


def measure_rerank(args, embedder: Embedder, result: dict) -> None:
    """Reranking the best candidates, taken from vector search alone and from both searches fused."""
    *_, relevant, ids, query_ids = load_sets(args)
    vectors = text_vectors(args, embedder)
    transform = (lambda m: cut(m, 1024)) if vectors[0].shape[1] > 1024 else (lambda m: m)
    name, depth = Path(args.reranker).name, args.rerank_depth
    percentile = lambda values, q: round(sorted(values)[min(len(values) - 1, int(len(values) * q))], 3) if values else None
    for pair, (query_vectors, document_vectors, docs, queries) in language_pairs(args, vectors).items():
        if pair not in args.rerank_sets:
            continue
        ranked = dense(transform(query_vectors), transform(document_vectors), ids)
        words = lexical(docs, queries)
        texts = {row["_id"]: document_text(row) for row in docs}
        orders: dict[str, dict] = {key: {} for key in ("dense", "fused", "dense_reranked", "fused_reranked", "union_reranked")}
        latencies, right, wrong = [], [], []
        for index in range(min(args.rerank_queries, len(queries))):
            query = query_ids[index]
            fused = fuse([ranked[index], words[index]], [1.0, args.word_weight])
            head = ranked[index][:depth]
            started = time.time()
            scores = dict(zip(head, rerank_scores(args.server, args.reranker, queries[index]["text"], head, texts)))
            latencies.append(time.time() - started)
            extra = [document for document in fused[:depth] if document not in scores]
            if extra:
                scores.update(zip(extra, rerank_scores(args.server, args.reranker, queries[index]["text"], extra, texts)))
            best_first = lambda documents: sorted(documents, key=lambda document: -scores[document])
            orders["dense"][query], orders["fused"][query] = ranked[index], fused
            orders["dense_reranked"][query] = best_first(head) + ranked[index][depth:]
            orders["fused_reranked"][query] = best_first(fused[:depth]) + fused[depth:]
            orders["union_reranked"][query] = best_first(list(scores))
            for document, value in scores.items():
                (right if document in relevant.get(query, ()) else wrong).append(value)
        entry: dict = {key: score(order, relevant) for key, order in orders.items()}
        entry["seconds_p50_p95"] = [round(statistics.median(latencies), 2), percentile(latencies, 0.95)]
        # Where a relevance floor could sit: wanted passages should score above it, the others below.
        entry["wanted_scores_p05_p25_p50"] = [percentile(right, q) for q in (0.05, 0.25, 0.5)]
        entry["other_scores_p50_p90_p99"] = [percentile(wrong, q) for q in (0.5, 0.9, 0.99)]
        result[f"rerank_{name}_depth{depth}_batch{args.rerank_batch}_{pair}"] = entry
        print(pair, json.dumps(entry), flush=True)
        save(args, result)
    result[f"memory_gb_with_{name}"] = server_memory_gb(args.server)


def measure_keywords(args, embedder: Embedder, result: dict) -> None:
    """Questions that are one rare word of the wanted passage, such as a code or a name: what word search is for."""
    english_docs, dutch_docs, *_, ids, _ = load_sets(args)
    vectors = text_vectors(args, embedder)
    transform = (lambda m: cut(m, 1024)) if vectors[0].shape[1] > 1024 else (lambda m: m)
    for name, docs, matrix in (("en", english_docs, vectors[0]), ("nl", dutch_docs, vectors[1])):
        tokens = {row["_id"]: set(re.findall(r"[^\W_]{6,}", document_text(row).lower())) for row in docs}
        counts: dict[str, int] = {}
        for found in tokens.values():
            for token in found:
                counts[token] = counts.get(token, 0) + 1
        queries, relevant = [], {}
        for row in docs:
            unique = sorted(token for token in tokens[row["_id"]] if counts[token] == 1)
            if unique and len(queries) < 300:
                queries.append({"_id": "k" + row["_id"], "text": unique[len(unique) // 2]})
                relevant["k" + row["_id"]] = {row["_id"]}
        query_ids = [query["_id"] for query in queries]
        query_vectors = cached(args, f"keywords-{name}", lambda: embedder.texts([query["text"] for query in queries], "query"))
        ranked = dense(transform(query_vectors), transform(matrix), ids)
        words = lexical(docs, queries)
        entry = {"dense": score(dict(zip(query_ids, ranked)), relevant), "lexical": score(dict(zip(query_ids, words)), relevant)}
        for weight in (1.0, 0.5, 0.25):
            entry[f"fused_words{weight}"] = score({q: fuse([v, w], [1.0, weight]) for q, v, w in zip(query_ids, ranked, words)}, relevant)
        result[f"keywords_{name}"] = entry
        print("keywords", name, json.dumps(entry), flush=True)


def measure_photos(args, embedder: Embedder, result: dict) -> None:
    paths = sorted(path for path in args.photos.iterdir() if path.suffix == ".jpg")
    labels = [path.stem for path in paths]
    started = time.time()
    images = embedder.images(paths)
    result["photos"] = {"seconds_per_image": round((time.time() - started) / len(paths), 2)}
    wanted_sets = {query: wanted for query, wanted in PHOTO_QUERIES.items() if wanted}
    for name, template in (embedder.profile.get("image_queries") or {"query": None}).items():
        wording = Embedder(embedder.server, embedder.model, {"query": template or embedder.profile["query"]})
        scores = wording.texts(list(PHOTO_QUERIES), "query") @ images.T
        rankings = {query: [labels[i] for i in np.argsort(-scores[row])] for row, query in enumerate(PHOTO_QUERIES)}
        entry = score(rankings, wanted_sets)
        flat = [(float(scores[row][col]), labels[col] in wanted)
                for row, wanted in enumerate(PHOTO_QUERIES.values()) for col in range(len(labels))]
        total = sum(hit for _, hit in flat)
        entry["best_floor"] = max(
            ({"floor": round(t, 3), "found": sum(s > t for s, hit in flat if hit), "wanted": total,
              "others": sum(s > t for s, hit in flat if not hit)} for t in [x / 200 for x in range(4, 180)]),
            key=lambda row: 2 * row["found"] / (row["found"] + row["others"] + row["wanted"]))
        entry["unrelated_max"] = round(max(float(scores[row].max()) for row, wanted in enumerate(PHOTO_QUERIES.values()) if not wanted), 3)
        entry["right_first"] = sum(labels[int(np.argmax(scores[row]))] in wanted for row, wanted in enumerate(PHOTO_QUERIES.values()) if wanted)
        result["photos"][name] = entry
    print("photos", json.dumps(result["photos"]), flush=True)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--server", required=True)
    parser.add_argument("--model", required=True)
    parser.add_argument("--profile", required=True, choices=sorted(PROFILES))
    parser.add_argument("--data", required=True, type=Path)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--cache", required=True, type=Path)
    parser.add_argument("--label")
    parser.add_argument("--stages", default="text,photos")
    parser.add_argument("--photos", type=Path)
    parser.add_argument("--reranker")
    parser.add_argument("--rerank-queries", type=int, default=100)
    parser.add_argument("--rerank-depth", type=int, default=30)
    parser.add_argument("--rerank-sets", default="nl,nl-en")
    parser.add_argument("--word-weight", type=float, default=0.5)
    parser.add_argument("--rerank-batch", default="2", help="label only: the server's MLX_VLM_RERANK_BATCH_SIZE")
    args = parser.parse_args()
    args.label = args.label or Path(args.model).name
    args.rerank_sets = args.rerank_sets.split(",")

    profile = PROFILES[args.profile]
    embedder = Embedder(args.server, args.model, profile)
    save(args, {"model": args.model, "profile": args.profile})
    for stage in args.stages.split(","):
        result: dict = {}
        if stage == "text" and profile.get("document"):
            measure_text(args, embedder, result)
        elif stage == "photos" and args.photos and profile.get("images"):
            measure_photos(args, embedder, result)
        elif stage == "rerank" and args.reranker and profile.get("document"):
            measure_rerank(args, embedder, result)
        elif stage == "keywords" and profile.get("document"):
            measure_keywords(args, embedder, result)
        save(args, result)


if __name__ == "__main__":
    main()
