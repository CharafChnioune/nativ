"""Request-shaped memory estimates at the pinned audio and embedding entry points."""
from __future__ import annotations

from contextlib import contextmanager
import contextvars
import functools

from . import inference


def audio_workspace(request):
    payload = request.payload
    pcm_bytes = int(getattr(getattr(payload, "audio", None), "nbytes", 0))
    sample_count = getattr(payload, "sample_count", 0) or 0
    # Diarization scans a spooled recording in windows rather than retaining
    # every decoded frame in RAM. The complete STT array above is materialized.
    pcm_bytes = max(pcm_bytes, min(sample_count, 30 * 16000) * 4)
    speech = getattr(payload, "request", None)
    text = getattr(speech, "input", "") or ""
    tokens = getattr(speech, "max_tokens", 0) or 0
    return max(0, pcm_bytes * 32 + len(text.encode("utf-8")) * 2048 + tokens * 32768)


def embedding_workspace(model, processor, items, *, images=False):
    if not items:
        return 0
    if images:
        # Keep decoded RGB, preprocessed tensors and vision encoder activations.
        image_processor = getattr(processor, "image_processor", None)
        size = getattr(image_processor, "size", {}) or {}
        size = size if isinstance(size, dict) else {}
        edge = int(size.get("longest_edge") or size.get("height") or size.get("width") or 1536)
        # Qwen3VLImageProcessor aliases longest_edge to max_pixels, already an area.
        pixel_limit = getattr(image_processor, "max_pixels", None)
        pixels = edge if edge > 0 and size.get("longest_edge") == pixel_limit == edge else edge * edge
        return len(items) * max(pixels, 1024**2) * 128
    config = getattr(model, "config", None)
    config = getattr(config, "text_config", config)
    width = getattr(config, "hidden_size", 4096) or 4096
    tok = getattr(processor, "tokenizer", processor)
    max_length = min(8192, int(getattr(tok, "model_max_length", 512) or 512))
    longest = min(max_length, max(len(text.encode("utf-8")) + 2 for text in items))
    return len(items) * longest * width * 16


@contextmanager
def temporary(models, owner, size):
    if not size:
        yield
        return
    from .host_admission import _synchronize
    with models._reserve(owner, size):
        try:
            yield
        finally:
            _synchronize()


def install_dictation_task(audio):
    # Attach the task to this upload before enqueueing. Request context does not cross the audio queue.
    parse = audio._parse_transcription_request

    @functools.wraps(parse)
    async def parsed(request, *, translate):
        payload = await parse(request, translate=translate)
        if not translate and request.headers.get("x-amsi-workload") == "dictation":
            payload.nativ_task = inference.dictation_task(payload)
        return payload

    audio._parse_transcription_request = parsed


def protect_audio(original, models):
    @functools.wraps(original)
    def run(request, *args, **kwargs):
        task = getattr(request.payload, "nativ_task", None)
        with inference.request_task(task), temporary(models, "audio-request", audio_workspace(request)):
            return original(request, *args, **kwargs)
    return run


def install_embeddings(module, models):
    inside = contextvars.ContextVar("nativ_embedding_workspace", default=False)
    def protect(original, images):
        @functools.wraps(original)
        def run(model, processor, items):
            if inside.get():
                return original(model, processor, items)
            size = embedding_workspace(model, processor, items, images=images)
            token = inside.set(True)
            try:
                with temporary(models, "embedding-request", size):
                    return original(model, processor, items)
            finally:
                inside.reset(token)
        return run
    module._embed = protect(module._embed, False)
    module._embed_images = protect(module._embed_images, True)
