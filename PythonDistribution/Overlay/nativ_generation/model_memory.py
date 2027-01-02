"""Model-cache and per-request memory claims for the pinned mlx-vlm host."""
from __future__ import annotations

import contextlib
import contextvars
import asyncio
import functools
import os
import threading
import time

from . import inference
from .contracts import GenerationError
from .memory import (ADMISSION_WAIT_SECONDS, MAX_WAITING_REQUESTS, GIB, MIB, MLX_CACHE_LIMIT_BYTES, NANO_INDEXES,
                     EXPERT_REQUEST_ROOM, TEXT_ROW_OVERHEAD_BYTES, MemoryGuard, checkpoint_estimate, fit_expert_cache,
                     local_checkpoint)


_scope = contextvars.ContextVar("nativ_model_memory_scope", default=None)
_pressure_guard = contextvars.ContextVar("nativ_worker_memory_guard", default=None)


def loaded_provider(result):
    """Report the library that supplied the resident model, never a request's claimed provider."""
    if not isinstance(result, tuple) or not result:
        return None
    package = type(result[0]).__module__.partition(".")[0]
    return {"mlx_audio": "mlx-audio", "mlx_vlm": "mlx-vlm", "nativ_earlybird": "nativ-earlybird"}.get(package)


def check_loading_memory():
    guard = _pressure_guard.get()
    if guard is not None:
        guard.check()


@contextlib.contextmanager
def guarded(guard):
    token = _pressure_guard.set(guard)
    try:
        yield
    finally:
        _pressure_guard.reset(token)

class PendingRows:
    """Retry a short-lived shortage without blocking the GPU thread that must free the first row."""

    def __init__(self, models, clock=time.monotonic):
        self.models = models
        self.clock = clock
        self.items = []

    @staticmethod
    def reject(request, error):
        from fastapi import HTTPException
        failure = HTTPException(error.status, error.public())
        for queue in {id(q): q for q in (request.rqueue, request.session) if q is not None}.values():
            queue.put(failure)
            queue.put(None)

    def take(self, new, capacity=None):
        now = self.clock()
        attempts = [(request, None) for request in new]
        kept = []
        for request, deadline, retry, error in self.items:
            if now >= deadline:
                self.reject(request, error)
            elif now >= retry and (capacity is None or len(attempts) < capacity):
                attempts.append((request, deadline))
            else:
                kept.append((request, deadline, retry, error))
        with self.models.lock:
            self.models.waiting -= len(self.items) - len(kept)
        self.items = kept
        return attempts

    def defer(self, request, deadline, error, paused=()):
        # A stopped answer is kept two minutes so it can go on, with the memory for all it could still write.
        # A request that waits for memory gets it: the stopped answer must then be asked again.
        now = self.clock()
        deadline = deadline if deadline is not None else now + ADMISSION_WAIT_SECONDS
        with self.models.lock:
            accepted = getattr(error, "can_wait", False) and self.models.waiting < MAX_WAITING_REQUESTS and deadline > now
            if accepted:
                self.items.append((request, deadline, now + .25, error))
                self.models.waiting += 1
        if not accepted:
            self.reject(request, error)
            return
        for session in paused:
            session.dispose("The stopped answer was let go to make room for a new request. Regenerate the response.")

    def close(self):
        for request, _, _, _ in self.items:
            self.reject(request, GenerationError("server_stopping", "Generation stopped before enough RAM became available.", status=503))
        with self.models.lock:
            self.models.waiting -= len(self.items)
        self.items.clear()


class Work:
    """A detached executor retains its caller's model pins until the work actually finishes."""

    def __init__(self, models, audio_request=None):
        self.models = models
        self.audio_request = audio_request
        self.new_audio_groups = set()
        self.references = 1
        self.groups = set()
        self.workspace = {}

    def retain(self):
        with self.models.lock:
            self.references += 1

    def close(self):
        with self.models.lock:
            self.references -= 1
            if self.references:
                return
            self.models.work.discard(self)
            if self.groups:
                self.models.touch(self.groups)
            for lease in self.workspace.values():
                lease.close()
            self.models.capacity_changed.notify_all()


class ModelMemory:
    def __init__(self, budget, *, clock=time.monotonic):
        self.budget = budget
        self.clock = clock
        self.lock = threading.RLock()
        self.work = set()
        self.rows = {}
        self.models = {}
        self.group_locks = {}
        self.last_used = clock()
        self.unload = None
        self.changed = threading.Event()
        self.translation_resident = False
        self.translation_provider = None
        self.trim_lock = threading.Lock()
        self.retire_on_owner = None
        self.capacity_changed = threading.Condition(self.lock)
        self.waiting = 0
        self.sample_lock = threading.Lock()
        self.sample_time = float("-inf")
        self.sample = None
        self.allocation_epoch = 0

    def pressure_sample(self):
        with self.sample_lock:
            if self.clock() - self.sample_time >= 2:
                self.sample = self.budget.read()
                self.sample_time = self.clock()
            return self.sample

    def guard(self):
        return MemoryGuard(read=self.pressure_sample, clock=self.clock, strict=True)

    def touch(self, groups):
        with self.lock:
            self.last_used = self.clock()
            for group in groups:
                if group in self.models:
                    self.models[group]["touched"] = self.last_used

    @contextlib.contextmanager
    def scope(self, *, audio_request=None):
        if _scope.get() is not None:
            yield
            return
        work = Work(self, audio_request)
        with self.lock:
            if not self.work and self.models:
                self.changed.set()
            self.work.add(work)
        token = _scope.set(work)
        try:
            yield
        finally:
            try:
                # The worker has synchronized. Drop only weights loaded by this cancelled job.
                # Previously warm models and weights pinned by other users remain available.
                if audio_request is not None and audio_request.cancel_event.is_set():
                    for group in work.new_audio_groups:
                        self.retire(group)
            finally:
                _scope.reset(token)
                work.close()

    def retain_work(self):
        work = _scope.get()
        if work is not None:
            work.retain()
        return work

    def pin(self, group):
        work = _scope.get()
        if work is not None:
            with self.lock:
                work.groups.add(group)

    def in_use(self, group):
        with self.lock:
            return (group == "text_generation" and bool(self.rows)) or any(
                group in item.groups for item in self.work if item is not _scope.get()
            )

    def _group_lock(self, group):
        with self.lock:
            return self.group_locks.setdefault(group, threading.RLock())

    def release_group(self, group):
        with self.lock:
            entry = self.models.pop(group, None)
        if entry:
            entry["lease"].close()
            with self.lock:
                self.capacity_changed.notify_all()

    def retire(self, group, cutoff=None):
        """Check TTL and activity again under the same lock used to pin or load this cache."""
        lock = self._group_lock(group)
        if not lock.acquire(blocking=False):
            return False
        try:
            with self.lock:
                entry = self.models.get(group)
                eligible = entry and (cutoff is None or entry["touched"] <= cutoff)
            if not eligible or self.in_use(group):
                return False
            return bool(self.unload(group))
        finally:
            lock.release()

    def _trim(self, group):
        if not self.trim_lock.acquire(blocking=False):
            return False
        try:
            return self._trim_other_groups(group)
        finally:
            self.trim_lock.release()

    def _trim_other_groups(self, group):
        work = _scope.get()
        with self.lock:
            candidates = sorted(self.models, key=lambda g: self.models[g]["touched"])
            pinned = set(work.groups) if work is not None else set()
        released = False
        for candidate in candidates:
            if candidate == group or candidate in pinned or self.in_use(candidate):
                continue
            if self.retire_on_owner:
                released = self.retire_on_owner(self, candidate, None) or released
            else:
                released = self.retire(candidate) or released
        return released

    def _reserve(self, group, size, *, protected_group=None, flexible_output=None):
        try:
            return self.budget.reserve(group, size, flexible_output=flexible_output)
        except GenerationError as error:
            if error.code != "insufficient_memory" or self.unload is None:
                raise
            if not self._trim(protected_group or group):
                raise
            return self.budget.reserve(group, size, flexible_output=flexible_output)

    def cached(self, app, original, model, args, kwargs):
        from fastapi import HTTPException
        waiting = False
        deadline = time.monotonic() + ADMISSION_WAIT_SECONDS
        try:
            # Keep Nano's admission, cache identity and MLX loader on the same offline snapshot.
            if isinstance(model, str) and model.lower() in NANO_INDEXES:
                model = str(local_checkpoint(model, kwargs.get("revision")))
            group = self.cache_group(app, model, kwargs.get("model_kind", "auto"))
            work = _scope.get()
            audio = work.audio_request if work is not None and group in ("stt", "tts") else None
            while True:
                try:
                    if audio is not None and audio.cancel_event.is_set():
                        raise HTTPException(499, "Audio analysis cancelled")
                    result = self._cached(app, original, model, group, args, kwargs)
                    if audio is not None and audio.cancel_event.is_set():
                        # A disconnect during loading must not start a fresh generation.
                        del result
                        raise HTTPException(499, "Audio analysis cancelled")
                    return result
                except GenerationError as error:
                    if error.code == "insufficient_memory" and self._trim(group):
                        continue
                    if error.code != "model_in_use" and not getattr(error, "can_wait", False):
                        raise
                    # The normal loaders run off-loop. A direct event-loop caller
                    # must remain responsive and can retry the explicit 409.
                    try:
                        asyncio.get_running_loop()
                    except RuntimeError:
                        pass
                    else:
                        raise error
                    with self.capacity_changed:
                        remaining = deadline - time.monotonic()
                        if remaining <= 0 or (not waiting and self.waiting >= MAX_WAITING_REQUESTS):
                            raise
                        if not waiting:
                            self.waiting += 1
                            waiting = True
                        self.capacity_changed.wait(min(.5, remaining))
        except GenerationError as error:
            raise HTTPException(error.status, error.public()) from None
        finally:
            if waiting:
                with self.lock:
                    self.waiting -= 1

    @staticmethod
    def cache_group(app, model, kind):
        if kind == "auto":
            return "image_generation" if app.is_image_generation_model(model) else "text_generation"
        if app._audio_model_kind(kind):
            return app._audio_cache_group(kind)
        return kind

    def _cached(self, app, original, model, group, args, kwargs):
        kind = kwargs.get("model_kind", "auto")
        with self._group_lock(group):
            # Cluster child admission is per rank (rank-local tensors, KV and workspace).
            if group == "text_generation" and self.budget.split_claim(model):
                return original(model, *args, **kwargs)
            cache = app._model_cache_registry().for_kind(group)
            adapter = args[0] if args else kwargs.get("adapter_path", app._INHERIT_ADAPTER)
            if adapter is app._INHERIT_ADAPTER:
                key = cache.get("cache_key")
                adapter = key[1] if key and key[0] == model else None
            fingerprint = app.runtime.config.fingerprint(kinds={group if kind == "auto" else kind})
            identity = (model, adapter, kwargs.get("revision"), fingerprint)
            draft = None
            if group == "text_generation":
                draft = app.runtime.config.draft_model or os.environ.get("MLX_VLM_DRAFT_MODEL")
            task = inference.model_task(group, adapter=adapter, draft=draft,
                                        distributed=getattr(app.runtime, "distributed_worker", None) is not None)
            with self.lock:
                entry = self.models.get(group)
            if cache and entry and entry["identity"] == identity:
                self.budget.validate(self.budget.status(), 0)
                selected = inference.for_model(task, entry["estimate"], fingerprint)
                current = entry.get("implementation")
                # Never evict an active incumbent to promote a newly eligible loader.
                # An incompatible resident must drain before the normal unload path below.
                if current is selected or (current is None and self.in_use(group)):
                    self.pin(group)
                    self._overlapping_work(group, entry)
                    entry["touched"] = self.clock()
                    entry["selection"] = inference.diagnostics(task, entry["estimate"], current,
                                                                busy=current is not selected)
                    return inference.load_model(current, original, entry["estimate"], model, args, kwargs)
            if cache:
                if self.in_use(group):
                    raise GenerationError("model_in_use", "This model is serving a request. Wait for it to finish before changing models.", status=409, retryable=True)
                self.unload(group)
            # Use one token for the resident text estimate. Tokenized requests reserve
            # their actual context and generation limit before GPU prefill.
            estimate = checkpoint_estimate(model, kind if kind != "auto" else group,
                                           revision=kwargs.get("revision"), context_tokens=1)
            extra = 0
            if adapter:
                extra += checkpoint_estimate(adapter, "adapter")["estimated_bytes"]
            if draft:
                extra += checkpoint_estimate(draft, "text_generation",
                                             context_tokens=app.get_configured_context_limit())["estimated_bytes"]
            if estimate.get("expert_cache_bytes"):
                capacity = (self.budget.status()["capacity_bytes"] or 0) - extra
                # Idle models of another kind go first, as they do for any model that does not fit.
                if estimate["estimated_bytes"] + EXPERT_REQUEST_ROOM > capacity and self._trim(group):
                    capacity = (self.budget.status()["capacity_bytes"] or 0) - extra
                fit_expert_cache(estimate, capacity)
                # mlx-vlm reads the limit here when it loads. Its own default counts the Engram tables as resident,
                # comes out at 0 and then never evicts an expert.
                os.environ["EXPERT_CACHE_GB"] = repr(estimate["expert_cache_bytes"] / 1e9)
            apc_limit = 0
            if group == "text_generation" and getattr(app.runtime.config, "apc_enabled", False):
                status = self.budget.status()
                configured = app.runtime.config.apc_memory_max_gb
                wanted = int(configured * GIB) if configured is not None else min(8 * GIB, (status["device_limit_bytes"] or 0) // 10)
                spare = max(0, (status["capacity_bytes"] or 0) - estimate["estimated_bytes"] - extra)
                # Leave most spare RAM for actual requests. Shrink the resident
                # prefix cache first when only the weights barely fit.
                apc_limit = min(wanted, spare // 4)
                extra += apc_limit
            size = estimate["estimated_bytes"] + extra
            lease = self.budget.reserve(group, size)
            self.pin(group)
            try:
                selected = inference.for_model(task, estimate, fingerprint)
                with self.lock:
                    self.allocation_epoch += 1
                    epoch = self.allocation_epoch
                    isolated = not self.rows and not any(item.groups - {group} for item in self.work)
                before = mlx_usage()["active_mlx_bytes"]
                result = inference.load_model(selected, original, estimate, model, args, kwargs)
                after = mlx_usage()["active_mlx_bytes"]
                with self.lock:
                    isolated = isolated and epoch == self.allocation_epoch and not self.rows
                if isolated and None not in (before, after) and after - before > size:
                    del result
                    raise GenerationError("model_memory_exceeded", "This model allocated more MLX memory than its reservation. Its cache was released.", status=409)
                post_status = self.budget.status()
                self.budget.validate(post_status, 0)
                apc = app._model_cache_registry().for_kind(group).get("apc_manager")
                if apc is not None:
                    with apc.lock:
                        apc.memory_max_bytes = min(apc.memory_max_bytes, apc_limit)
                        apc.memory_reserve_bytes = max(apc.memory_reserve_bytes, post_status["headroom_bytes"])
                # Shared MLX counters can change on concurrent worker threads. Never
                # credit more than the weight estimate toward OS-resident bytes.
                materialized = min(estimate["weights_bytes"], max(0, after - before)) if isolated and None not in (before, after) else 0
                lease.mark_resident(materialized)
                with self.lock:
                    first = not self.models
                    self.models[group] = dict(lease=lease, identity=identity, estimate=estimate, materialized=materialized,
                                              provider=loaded_provider(result), implementation=selected,
                                              selection=inference.diagnostics(task, estimate, selected),
                                              apc=apc, cache_budget_bytes=apc_limit, touched=self.clock())
                    work = _scope.get()
                    if work is not None and work.audio_request is not None and group in ("stt", "tts"):
                        work.new_audio_groups.add(group)
                    if first:
                        self.changed.set()
                return result
            except BaseException:
                # A partially published cache must be detached before releasing its claim.
                try:
                    if app._model_cache_registry().for_kind(group):
                        self.unload(group)
                finally:
                    lease.close()
                raise

    def _overlapping_work(self, group, entry):
        # Text rows reserve separately after tokenization. Other host requests can
        # overlap using identical weights, and each requires its own workspace.
        if group == "text_generation":
            return
        work = _scope.get()
        if work is not None and group not in work.workspace and self.in_use(group):
            work.workspace[group] = self.budget.reserve(group + "-request", entry["estimate"]["workspace_bytes"])

    def reserve_row(self, generator, request):
        prompt_tokens, max_tokens = request.prompt_tokens, request.args.max_tokens
        if type(prompt_tokens) is not int or type(max_tokens) is not int or prompt_tokens < 0 or max_tokens < 0:
            raise GenerationError("memory_estimate_unknown", "A bounded generation length is required.", status=409)
        if self.budget.split_claim(generator.model_path, prompt_tokens + max_tokens):
            return
        with self.lock:
            entry = self.models.get("text_generation")
            if entry is None:
                raise GenerationError("model_not_resident", "The model was unloaded before generation could begin.", status=409, retryable=True)
            row_bytes = entry["estimate"]["kv_bytes"]
        store = getattr(getattr(generator, "model", None), "moe_offload_store", None)
        if store is not None:
            # An expert cache fills while the model answers. What it holds is used memory by now; counted as
            # memory to come as well, the second request to a 70 GB cache was refused.
            entry["lease"].mark_resident(entry["materialized"] + store.stats()["resident_bytes"])
        context = max(1, prompt_tokens + max_tokens)
        media = sum(getattr(v, "nbytes", 0) for v in (request.raw_inputs or {}).values())
        flexible = getattr(request.args, "_nativ_max_output", False)
        size = row_bytes * context + TEXT_ROW_OVERHEAD_BYTES + media
        lease = self._reserve("text-generation-request", size, protected_group="text_generation",
                              flexible_output=(max_tokens, row_bytes) if flexible else None)
        if flexible:
            request.args.max_tokens -= (size - lease.record["estimated_bytes"]) // row_bytes
        with self.lock:
            self.allocation_epoch += 1
            self.rows[id(request.session or request.rqueue)] = (generator, lease)

    def reconcile_rows(self, generator, live):
        with self.lock:
            retired = [key for key, (owner, _) in self.rows.items() if owner is generator and key not in live]
            if not retired:
                return
            # The worker may still have queued GPU commands for the last emitted token.
            from .host_admission import _synchronize
            _synchronize()
            for key in retired:
                self.rows.pop(key)[1].close()
            self.touch({"text_generation"})
            self.capacity_changed.notify_all()

    def install(self, app):
        original_get = app._get_cached_model
        @functools.wraps(original_get)
        def get(model_path, *args, **kwargs):
            return self.cached(app, original_get, model_path, args, kwargs)
        app._get_cached_model = get

        original_unload = app._unload_model_cache_group
        @functools.wraps(original_unload)
        def unload(group):
            with self._group_lock(group):
                if self.in_use(group):
                    raise GenerationError("model_in_use", "A live request still owns this model.", status=409, retryable=True)
                generator = app._model_cache_registry().for_kind(group).get("response_generator")
                result = original_unload(group)
                thread = getattr(generator, "_thread", None)
                if thread is not None and thread.is_alive() and thread is not threading.current_thread():
                    # The upstream ten-second stop timeout can detach a still-draining
                    # worker. Keep the reservation until it releases model ownership.
                    thread.join()
                self.release_group(group)
                return result
        self.unload = app._unload_model_cache_group = unload


def mlx_usage():
    active = cache = peak = None
    try:
        import mlx.core as mx
        active, cache, peak = mx.get_active_memory(), mx.get_cache_memory(), mx.get_peak_memory()
    except (ImportError, AttributeError, RuntimeError):
        pass
    return dict(active_mlx_bytes=active, cache_bytes=cache, peak_mlx_bytes=peak)


def set_allocator_limits(budget):
    """The allocator limit is an additional MLX guideline. Admission still enforces the reserve."""
    status = budget.status()
    limit = status["budget_bytes"]
    if limit:
        import mlx.core as mx
        mx.set_memory_limit(min(limit, mx.get_memory_limit()))
        mx.set_cache_limit(min(MLX_CACHE_LIMIT_BYTES, max(64 * MIB, limit // 16)))
