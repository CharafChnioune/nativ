"""Fit automatic chat output after mlx-vlm renders and tokenizes the actual prompt."""
from __future__ import annotations

import contextvars
import functools


_request_limit = contextvars.ContextVar("nativ_context_limit", default=None)


def caller_limit(value):
    return value if type(value) is int and 0 < value <= 16_777_216 else None


async def forward(request, call_next, limit):
    # Compaction happens before generation args exist. Its scope travels with
    # the downstream request task, including streamed and deferred compaction.
    token = _request_limit.set(caller_limit(limit) or 0)
    try:
        return await call_next(request)
    finally:
        _request_limit.reset(token)


def context_limit(config, configured, caller=None):
    """Some families declare their text window under a different key from mlx-vlm's compactor."""
    if caller:
        configured = min(configured, caller) if configured else caller
    def field(value, name):
        return value.get(name) if isinstance(value, dict) else getattr(value, name, None)

    for section in ("text_config", "llm_config", "language_config", None):
        text = field(config, section) if section else config
        for key in ("max_position_embeddings", "model_max_length", "max_sequence_length",
                    "seq_length", "n_positions", "context_length"):
            size = field(text, key)
            if type(size) is int and 0 < size <= 10_000_000:
                return min(configured, size) if configured else size
    return configured or 262_144


def install(generation, normalization):
    """The pinned host checks prompt + max_tokens before its normal per-row RAM admission."""
    from mlx_vlm.server import compaction
    original_limit = compaction._context_limit

    @functools.wraps(original_limit)
    def compact_limit(config, *, required=True):
        limit = _request_limit.get()
        if limit is None:
            return original_limit(config, required=required)
        return context_limit(config, generation.get_configured_context_limit(), limit)

    compaction._context_limit = compact_limit
    build = normalization._build_gen_args

    @functools.wraps(build)
    def build_args(request, *args, **kwargs):
        result = build(request, *args, **kwargs)
        automatic = getattr(request, "nativ_max_output", None) is True
        if automatic:
            result._nativ_max_output = True
            result._nativ_context_limit = caller_limit(getattr(request, "nativ_context_limit", None))
        if (automatic or result.reasoning_effort is not None) and getattr(request, "thinking_budget", None) is None:
            result.thinking_budget = None
        return result

    normalization._build_gen_args = build_args

    # Both preflight and generation have the exact token count at this hook, including
    # image tokens and the continuation prefix. Avoid a second tokenizer or a global cap.
    current = contextvars.ContextVar("nativ_output", default=None)
    original_check = generation._check_configured_context_budget

    def scoped(method):
        @functools.wraps(method)
        def run(self, prompt, images=None, audio=None, args=None, *tail, **kwargs):
            token = current.set((self, args) if getattr(args, "_nativ_max_output", False) else None)
            try:
                return method(self, prompt, images, audio, args, *tail, **kwargs)
            finally:
                current.reset(token)
        return run

    @functools.wraps(original_check)
    def check(prompt_tokens, max_tokens):
        active = current.get()
        if active is not None:
            generator, args = active
            limit = context_limit(generator.config, generation.get_configured_context_limit(), args._nativ_context_limit)
            # A card output limit and the compactor's remaining budget are already ceilings.
            max_tokens = min(max_tokens, limit - prompt_tokens)
            if max_tokens <= 0:
                raise generation.PromptTooLongError(
                    f"No output tokens remain after {prompt_tokens} prompt tokens in a {limit} token context."
                )
            args.max_tokens = max_tokens
        return original_check(prompt_tokens, max_tokens)

    cls = generation.ResponseGenerator
    cls.validate_context_budget = scoped(cls.validate_context_budget)
    cls.generate = scoped(cls.generate)
    generation._check_configured_context_budget = check
