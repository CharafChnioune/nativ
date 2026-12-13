"""Plan contiguous mlx-vlm pipeline ranks against each Mac's current admission budget."""
from __future__ import annotations

import math
import re

PIPELINE_FAMILIES = frozenset({
    "deepseek_v2", "deepseek_v3", "deepseek_v32", "deepseek_v4", "glm4_moe",
    "glm4_moe_lite", "glm_moe_dsa", "kimi_k25", "ministral3", "muse_spark", "xing4_0",
})
_LAYER = re.compile(r"(?:^|\.)layers\.(\d+)\.")
_NOT_LANGUAGE = re.compile(r"vision|visual|image|audio|mm_projector|multi_modal")
MAX_RANKS = 64


class ClusterError(RuntimeError):
    def __init__(self, code: str, message: str, *, node: str | None = None, status: int = 409, details=None):
        super().__init__(f"{code}: {message}")
        self.code, self.message, self.node, self.status = code, message, node, status
        self.details = details or {}

    def as_dict(self):
        return {"code": self.code, "message": self.message, "node": self.node, **self.details}


def layer_of(key):
    match = _LAYER.search(key)
    return int(match.group(1)) if match and not _NOT_LANGUAGE.search(key) else None


def layer_bytes(sizes):
    per, shared = {}, 0
    for name, size in sizes.items():
        layer = layer_of(name)
        if layer is None:
            shared += size
        else:
            per[layer] = per.get(layer, 0) + size
    return per, shared


def layer_range(split, rank):
    start = sum(split[rank + 1:])
    return start, start + split[rank]


def shard_files(weight_map, start, end):
    return {f for k, f in weight_map.items() if (layer := layer_of(k)) is None or start <= layer < end}


def _partition(layers, capacities, cost):
    """Minimize the highest occupied RAM fraction, preserving contiguous layer order."""
    def fit(ratio):
        previous = {0}
        steps = []
        for rank in reversed(range(len(capacities))):
            table, covered = {}, 0
            limit = capacities[rank] * ratio
            for start in sorted(previous):
                # Longer intervals only get more expensive. A given end boundary
                # needs one feasible predecessor, even for uneven or MoE layers.
                for end in range(max(start + 1, covered + 1), layers - rank + 1):
                    if cost(start, end) > limit:
                        break
                    table[end] = start
                    covered = end
            if not table:
                return None
            steps.append(table)
            previous = table.keys()
        if layers not in previous:
            return None
        end, split = layers, []
        for step in reversed(steps):
            start = step[end]
            split.append(end - start)
            end = start
        return split

    split = fit(1)
    if split is not None:
        low, high = 0., 1.
        for _ in range(20):
            mid = (low + high) / 2
            alternative = fit(mid)
            if alternative:
                split, high = alternative, mid
            else:
                low = mid
    return split


def weighted_split(num_layers, per, shared, capacities):
    from itertools import accumulate
    if not capacities or set(per) != set(range(num_layers)) or not per or min(per.values()) <= 0:
        raise ClusterError("cluster_insufficient_memory", "Each rank needs at least one contiguous decoder layer.")
    weights = [0, *accumulate(per[i] for i in range(num_layers))]
    result = _partition(num_layers, capacities, lambda start, end: shared + weights[end] - weights[start])
    if result is None:
        raise ClusterError("cluster_insufficient_memory", "The model does not fit across these Macs.")
    return result


def decide(repo, revision, config, per, shared, candidates, estimate, context_tokens, force_split=False):
    """Candidates are ordered local first. Choose one machine, then the smallest viable rank set."""
    if not candidates or not isinstance(context_tokens, int) or not 1 <= context_tokens <= 2**27:
        raise ClusterError("cluster_invalid_plan", "A positive bounded context and a host are required.", status=422)
    whole = estimate(sum(per.values()) + shared, config, context_tokens=context_tokens)
    model_type = str(config.get("model_type", ""))
    result = {"repo": repo, "revision": revision, "family": model_type, "context_tokens": context_tokens,
              "estimated_bytes": whole["estimated_bytes"], "ranks": [], "mode": "unavailable"}
    if not force_split:
        # Cached copies win over a download, with the local Mac first on ties.
        for candidate in sorted(candidates, key=lambda c: (not c.get("cached", False), not c.get("local", False))):
            if candidate.get("busy") or candidate["capacity"] < whole["estimated_bytes"]:
                continue
            return dict(result, mode="local" if candidate.get("local") else "peer", endpoint=candidate.get("node"))
    if model_type not in PIPELINE_FAMILIES:
        return dict(result, code="cluster_model_unsupported", reason="This mlx-vlm model family has no qualified pipeline.")
    n = len(per)
    if not n or set(per) != set(range(n)):
        return dict(result, code="cluster_layer_metadata", reason="The pinned snapshot has an incomplete layer map.")
    # KV is per decoder layer; every rank also holds token/vision weights and a workspace.
    per_kv = math.ceil(whole["kv_bytes"] / n)
    from functools import lru_cache
    from itertools import accumulate
    weights_prefix = [0, *accumulate(per[i] for i in range(n))]
    @lru_cache(maxsize=None)
    def cost(start, end):
        weights = shared + weights_prefix[end] - weights_prefix[start]
        workspace = estimate(weights, config, context_tokens=context_tokens)["workspace_bytes"]
        return weights + per_kv * (end - start) + workspace
    minimum = min(cost(i, i + 1) for i in range(n))
    eligible = [c for c in candidates if not c.get("busy") and c["capacity"] >= minimum]
    if not eligible or not eligible[0].get("local"):
        return dict(result, code="cluster_insufficient_memory", reason="The host cannot hold its smallest rank.")
    peers = sorted(eligible[1:], key=lambda c: (-c["capacity"], c["node"]))
    for count in range(1, min(len(peers), n - 1, MAX_RANKS - 1) + 1):
        chosen = [eligible[0], *peers[:count]]
        split = _partition(n, [c["capacity"] for c in chosen], cost)
        if split is None and count > 1:
            chosen[1:] = reversed(chosen[1:])
            split = _partition(n, [c["capacity"] for c in chosen], cost)
        if split is None:
            continue
        ranks = []
        for rank, c in enumerate(chosen):
            start, end = layer_range(split, rank)
            weights = shared + weights_prefix[end] - weights_prefix[start]
            ranks.append({"rank": rank, "node": c.get("node"), "start_layer": start, "end_layer": end,
                          "weight_bytes": weights, "estimated_bytes": cost(start, end)})
        return dict(result, mode="split", split=split, ranks=ranks)
    return dict(result, code="cluster_insufficient_memory", reason="No compatible group has room for all layers, caches and workspace.")
