"""Local implementation choice, inside the executing Mac's existing admission boundary."""
from __future__ import annotations

import contextlib
import contextvars
from dataclasses import dataclass, field
import functools
import hashlib
import json
import math
from pathlib import Path
import re
import subprocess
import sys
from typing import Callable


@dataclass(frozen=True)
class Mac:
    model: str
    chip: str
    memory: int


@functools.lru_cache(maxsize=1)
def serving_mac():
    """Only local hardware identifies a profile. No peer names, serial numbers or client hints."""
    if sys.platform != "darwin":
        return None
    try:
        model, chip, memory = subprocess.check_output(
            ["/usr/sbin/sysctl", "-n", "hw.model", "machdep.cpu.brand_string", "hw.memsize"],
            text=True, timeout=1, stderr=subprocess.DEVNULL,
        ).splitlines()
        if model and chip and int(memory) > 0:
            return Mac(model, chip, int(memory))
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    return None


@dataclass(frozen=True)
class Checkpoint:
    repo: str
    revision: str
    precision: str
    config_sha256: str
    weights_bytes: int
    folder: Path | None = field(default=None, compare=False, repr=False)


@functools.lru_cache(maxsize=256)
def _digest(path, identity):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def file_digest(path):
    info = path.stat()
    return _digest(path, (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns))


def checkpoint(folder, config, weights):
    """Identify a pinned local snapshot using the config already read for RAM admission."""
    try:
        location = folder.resolve(strict=True)  # includes the paired audio loader's alias
        variant = location.name if location.name in ("4bit", "5bit", "6bit", "8bit", "bf16") else None
        folder = location.parent if variant else location
        if not re.fullmatch(r"[a-fA-F0-9]{40}", folder.name):
            return None
        if folder.parent.name == "snapshots" and folder.parent.parent.name.startswith("models--"):
            repo = folder.parent.parent.name.removeprefix("models--")
        elif folder.parent.parent.name == "nativ-translation":
            repo = folder.parent.name
        else:
            return None
        quant = config.get("quantization") or config.get("quantization_config")
        if quant is not None:
            bits = quant.get("bits")
            if type(bits) is not int or not 1 <= bits <= 16:
                return None
            precision = f"{bits}bit"
        else:
            dtype = config.get("torch_dtype") or config.get("dtype")
            precision = {"float16": "fp16", "bfloat16": "bf16", "float32": "fp32"}.get(dtype, dtype)
            if precision not in ("fp16", "bf16", "fp32"):
                return None
        if variant and precision != variant:
            return None
        digest = hashlib.sha256(json.dumps(config, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
        return Checkpoint(repo.replace("--", "/", 1), folder.name, precision, digest, weights, location)
    except (AttributeError, OSError, RuntimeError, TypeError, ValueError):
        return None


@dataclass(frozen=True)
class Task:
    name: str
    features: frozenset[str] = frozenset()
    keep: str | None = None


_task = contextvars.ContextVar("nativ_inference_task", default=None)


@contextlib.contextmanager
def request_task(task):
    token = _task.set(task)
    try:
        yield
    finally:
        _task.reset(token)


def dictation_task(payload):
    """Only the app's plain dictation contract can use a dictation comparison."""
    request = payload.request
    if (payload.translate or request.task != "transcribe" or request.response_format != "json"
            or request.stream or request.word_timestamps or request.timestamp_granularities
            or request.prompt or request.system_prompt or request.context or request.text
            or request.transcript_mode or request.max_tokens is not None or request.temperature is not None
            or request.chunk_duration != 30 or request.frame_threshold != 25 or request.prefill_step_size != 2048):
        return Task("dictation", keep="custom_transcription")
    return Task("dictation", frozenset({"language=" + (request.language or "auto"), f"rate={payload.sample_rate}"}))


def translation_task(metadata, modalities, route):
    """Old clients, captions and unrelated language pairs stay on their original path."""
    if not isinstance(metadata, dict):
        return None
    pair = metadata.get("source"), metadata.get("target")
    mode, voice, source = metadata.get("mode"), metadata.get("voice"), metadata.get("input")
    if (pair not in (("nl", "es"), ("es", "nl")) or mode not in ("direct", "fixed")
            or voice not in ("default", "female", "male") or source not in ("microphone", "systemAudio")
            or ("audio" in modalities) != (mode == "direct")):
        return None
    return Task("translation", frozenset(("-".join(pair), mode, voice, source, route)))


def for_translation(task, estimate, instructions, limit):
    if task is None or not IMPLEMENTATIONS:
        return None
    # Bind evidence to the exact interpreter prompt and generation limit. Never persist instructions.
    settings = hashlib.sha256(json.dumps([instructions, limit]).encode()).hexdigest()
    return select(task, getattr(estimate, "snapshot", None), settings, estimate["estimated_bytes"])


def chat_task(payload, observation):
    """Keep only capability requirements in the request context, never a prompt or tool arguments."""
    if any(payload.get(k) is not None for k in (
            "engine", "provider", "draft_model", "draft_kind", "spec_draft_model", "adapter_path",
            "kv_bits", "kv_group_size", "quantization", "precision", "chat_template", "chat_template_kwargs",
            "logprobs", "top_logprobs", "logit_bias", "tool_parser", "grammar", "parallel_tool_calls")):
        return Task("chat", keep="explicit_configuration")
    # Responses stores the first turn by default. Keep the provider that owns its continuation.
    if (observation.endpoint.endswith("responses") and payload.get("store") is not False
            or observation.endpoint.endswith("responses/compact") or any(payload.get(k) for k in (
            "continuation", "previous_response_id", "conversation", "session_id", "continue_final_message",
            "resumable", "context_management", "transient_context", "tool_result_context"))):
        return Task("chat", keep="session")
    features = {"responses" if observation.endpoint.endswith("responses") else "completions"}
    if observation.stream:
        features.add("stream")
    if observation.structured_output:
        output = payload.get("response_format")
        if output is None and isinstance(payload.get("text"), dict):
            output = payload["text"].get("format")
        if not isinstance(output, dict) or output.get("type") not in ("text", "json_schema", "json_object"):
            return Task("chat", keep="custom_output")
        features.add("output=" + output["type"])
    if (observation.thinking_enabled or payload.get("reasoning") or payload.get("reasoning_effort")
            or payload.get("thinking_budget") is not None):
        features.add("reasoning")
    if observation.image_count:
        features.add("vision")
    if observation.audio_count:
        features.add("audio")
    if payload.get("tools") or payload.get("tool_choice") or payload.get("functions"):
        features.add("tools")
        if payload.get("tool_choice") not in (None, "auto"):
            features.add("tool_choice")
    if payload.get("nativ_max_output"):
        features.add("automatic_output")
    if payload.get("nativ_context_limit") is not None:
        features.add("bounded_context")
    messages = payload.get("messages", payload.get("input"))
    if not isinstance(messages, (list, str)):
        return Task("chat", keep="unknown_input")
    if isinstance(messages, str):
        return Task("chat", frozenset(features))
    for message in messages:
        if not isinstance(message, dict):
            return Task("chat", keep="unknown_input")
        if message.get("role") in ("assistant", "tool") or message.get("tool_calls") or message.get("type") in (
                "function_call", "function_call_output"):
            return Task("chat", keep="session")
        parts = message.get("content")
        if isinstance(parts, list) and any(
                not isinstance(part, dict) or part.get("type") not in
                ("text", "input_text", "output_text", "image_url", "input_image", "input_audio") for part in parts):
            return Task("chat", keep="unknown_input")
    return Task("chat", frozenset(features))


def model_task(group, *, adapter, draft, distributed):
    task = _task.get()
    if task is None or group != {"chat": "text_generation", "dictation": "stt"}.get(task.name):
        # Includes preloads, saved vector spaces, media, private commands and other audio jobs.
        return Task(group, keep="existing_pipeline")
    if distributed:
        return Task(task.name, keep="split")
    if adapter:
        return Task(task.name, keep="adapter")
    if draft:
        return Task(task.name, keep="draft")
    return task


@dataclass(frozen=True)
class DirectionReview:
    """One reviewed direction, including endpoint detection and audible playback."""
    distinct_human_clips: int
    meaning_preserved: float
    critical_errors: int
    warm: int
    cold: int
    median_ms: float
    p95_ms: float
    complete_acoustic_review: bool

    def passes(self):
        return (self.complete_acoustic_review and self.distinct_human_clips >= 30
                and .90 <= self.meaning_preserved <= 1 and self.critical_errors == 0
                and self.warm >= 100 and self.cold >= 10
                and 0 < self.median_ms <= 800 and self.median_ms <= self.p95_ms <= 1500)


@dataclass(frozen=True)
class Implementation:
    """A shipped adapter and its reviewed comparison against the same incumbent.

    A cache loader must honor the host cache, cancellation, stream and unload contracts.
    A translation adapter runs a turn on the resident engine with its VAD and codec.
    Both must fit the existing reservation and use only already installed files.
    """
    task: Task
    mac: Mac
    checkpoint: Checkpoint
    files_sha256: tuple[tuple[str, str], ...]
    settings: str
    run: Callable
    compatible: bool
    critical_regressions: int
    quality_delta_lower_bound: float
    speedup: float
    peak_bytes: int
    nl_es: DirectionReview | None = None
    es_nl: DirectionReview | None = None

    def qualifies(self):
        if not (self.compatible and self.critical_regressions == 0 and math.isfinite(self.quality_delta_lower_bound)
                and self.quality_delta_lower_bound >= 0 and math.isfinite(self.speedup) and self.speedup > 1):
            return False
        if self.task.name == "translation":
            return all(review is not None and review.passes() for review in (self.nl_es, self.es_nl))
        return self.task.name in ("dictation", "chat")

    def installed(self, folder):
        # Pins belong to the app release, including tokenizer, template and weight shards.
        if not folder or not self.files_sha256 or not callable(self.run):
            return False
        names = {name for name, _ in self.files_sha256}
        if ("config.json" not in names or len(names) != len(self.files_sha256)
                or not any(name.endswith((".safetensors", ".npz")) for name in names)
                or any(Path(name).is_absolute() or ".." in Path(name).parts for name in names)):
            return False
        try:
            # A matching revision and total size cannot certify a partial shard set or a changed template.
            required = {p.relative_to(folder).as_posix() for p in folder.rglob("*")
                        if p.suffix in (".safetensors", ".npz", ".json", ".model", ".jinja", ".tiktoken",
                                        ".txt", ".vocab", ".bin", ".py") and p.is_file()}
            if not required.issubset(names):
                return False
            return all(file_digest(folder / name) == expected for name, expected in self.files_sha256)
        except OSError:
            return False


# Release-owned code only. No replacement in the initial comparison qualified.
# Requests, model directories and development benchmark reports cannot add entries.
IMPLEMENTATIONS: tuple[Implementation, ...] = ()


def select(task, snapshot, settings, reserved_bytes):
    """Run after RAM admission. Compare performance only within the exact qualified group."""
    if task.keep or not IMPLEMENTATIONS or snapshot is None or not settings:
        return None
    mac = serving_mac()
    if mac is None:
        return None
    return max((item for item in IMPLEMENTATIONS
                if item.task == task and item.mac == mac and item.checkpoint == snapshot
                and item.settings == settings and 0 < item.peak_bytes <= reserved_bytes
                and item.qualifies() and item.installed(snapshot.folder)),
               key=lambda item: item.speedup, default=None)


def for_model(task, estimate, fingerprint):
    return select(task, getattr(estimate, "snapshot", None), fingerprint, estimate.get("estimated_bytes", 0))


def load_model(selected, original, estimate, model, args, kwargs):
    if selected is None:
        return original(model, *args, **kwargs)
    # Keep the original model ID for the host cache while loading from the verified local folder.
    # Do not retry an adapter failure with a different implementation.
    return selected.run(estimate.snapshot.folder, *args, cache_model=model, **kwargs)


def diagnostics(task, estimate, selected, *, busy=False):
    snapshot = getattr(estimate, "snapshot", None)
    reason = task.keep or "no_qualified_replacement"
    if selected:
        reason = "qualified"
    elif busy:
        reason = "model_in_use"
    return dict(workload=task.name, reason=reason, precision=snapshot.precision if snapshot else None)
