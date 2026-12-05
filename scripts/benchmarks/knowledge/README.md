# Knowledge measurement

How the default models of [Knowledge](../../../Docs/features/knowledge.md) were chosen, and how to
measure another model the same way. The results are in [`m0-evidence.json`](m0-evidence.json).

```sh
python3 fetch_datasets.py <data>                      # SciFact in English and Dutch, 2,000 passages
# start a model server, then for each model:
python3 measure.py --server http://127.0.0.1:8080 --model <embedding model> --profile qwen3-vl \
    --data <data> --cache <vectors> --out m0-evidence.json \
    --stages text,photos,keywords,rerank --photos <folder of labelled photos> --reranker <reranker>
```

Use the Python of the app's bundled runtime (`…/mlx-vlm-server/python/bin/python3 -I`); it has
numpy and talks to the server over HTTP only. `--profile` picks the prompt wording, which must stay
the same as in `KnowledgeEmbeddingProfile.swift`. Stages:

- `text`: vector search, word search and both fused, for English, Dutch and Dutch questions on
  English passages, plus three checks before any number counts: the model's wording must beat a
  bare question, the end of a long passage must still change its vector, and vectors are cut to
  1,024 and 512 dimensions to see what that costs.
- `photos`: questions against pictures, with several wordings and the score floor that separates
  matching from unrelated pictures best.
- `keywords`: questions that are one rare word, where word search matters.
- `rerank`: the reranker on the best 20 or 30 candidates, with its latency.

Vectors are kept in `--cache`, so a later stage does not embed again.
