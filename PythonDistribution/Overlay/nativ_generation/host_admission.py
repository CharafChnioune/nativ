"""Actual base-worker lifetimes share generation's cross-process admission.

The host may batch existing inference requests together. A generation/native
Translate lease excludes the whole host group. HTTP disconnect only releases
observation; worker and shielded thread claims persist until actual MLX work ends.
"""
from __future__ import annotations
import asyncio
from contextlib import asynccontextmanager, contextmanager, nullcontext
import contextvars
import functools
import fcntl
import importlib
import json
import hmac
import logging
import os
from pathlib import Path
import threading
from .contracts import GenerationError
from . import automatic_output
from .memory import IDLE_TIMEOUT_SECONDS, MIB, memory_budget
from .model_memory import ModelMemory, PendingRows, check_loading_memory, guarded, loaded_provider, mlx_usage, set_allocator_limits
from .resources import ComputeAdmission
from .workload_memory import install_dictation_task, install_embeddings, protect_audio

_request_host=contextvars.ContextVar('nativ_host_admission',default=None)
_audio_receive = contextvars.ContextVar("nativ_audio_receive", default=None)
# Set on a thread that already owns the exclusive lease (the Images executor); nested host calls reuse it.
exclusive_owner=contextvars.ContextVar('nativ_exclusive_owner',default=False)
chat_image=contextvars.ContextVar('nativ_chat_image',default=False)
_original_to_thread=asyncio.to_thread
_MANAGER=None
# Set by nativ_server when install() fails; local generation then refuses work.
UNAVAILABLE=None

class HostClaim:
    def __init__(self,owner):self.owner=owner;self.closed=False
    def close(self):
        with self.owner.lock:
            if not self.closed:self.closed=True;self.owner.release()
    def __enter__(self):return self
    def __exit__(self,*args):self.close()

class HostAdmission:
    def __init__(self,admission,*,borrowed_fd=None,models=None):
        self.admission=admission;self.borrowed_fd=borrowed_fd;self.lock=threading.RLock();self.active=0;self.lease=None
        self.models=models
        self.maintenance=False
    def acquire(self):
        with self.lock:
            if self.maintenance:
                raise GenerationError('compute_busy','Idle models are being unloaded. Retry after cleanup.',status=409,retryable=True)
            if self.active==0 and self.borrowed_fd is None:
                self.lease=self.admission.try_acquire('host-inference')
                if self.lease is None:raise GenerationError('compute_busy','Another local generation or Live Translate owns compute. Wait or explicitly stop it.',status=409,retryable=True)
            self.active+=1
        return HostClaim(self)
    def release(self):
        with self.lock:
            self.active-=1
            if self.active==0 and self.lease:self.lease.close();self.lease=None
    def idle(self):
        with self.lock:return self.active==0

    @contextmanager
    def idle_access(self):
        lease=None
        with self.lock:
            if self.active or self.maintenance:
                raise GenerationError('compute_busy','A local request still owns compute.',status=409,retryable=True)
            if self.borrowed_fd is None:
                lease=self.admission.try_acquire('unload-idle')
                if lease is None:
                    raise GenerationError('compute_busy','A local worker still owns compute.',status=409,retryable=True)
            self.maintenance=True
        try:
            yield
        finally:
            with self.lock:
                self.maintenance=False
                if lease:lease.close()

async def scoped_to_thread(host,func,*args,**kwargs):
    """Shield executor scheduling, retaining its claim even if the awaiter leaves."""
    claim=host.acquire();context=contextvars.copy_context()
    work=host.models.retain_work() if host.models else None
    def release():
        if work:work.close()
        claim.close()
    def run():
        try:
            with guarded(host.models.guard()) if host.models else nullcontext():
                return func(*args,**kwargs)
        finally:release()
    try:future=asyncio.get_running_loop().run_in_executor(None,context.run,run)
    except BaseException:release();raise
    try:return await asyncio.shield(future)
    except asyncio.CancelledError:
        def drain(done):
            try:done.exception()
            except BaseException:pass
        future.add_done_callback(drain);raise

class HostAdmissionMiddleware:
    def __init__(self,app,host):self.app=app;self.host=host
    @staticmethod
    def heavy(scope):
        path=scope.get('path','')
        if path.startswith(('/v1/music/','/v1/video/','/images','/v1/images','/routines/','/v1/routines/','/v1/cluster/','/v1/amsi/')) or path=='/v1/generation/prepare-compute':return False
        return scope['type']=='websocket' or (scope['type']=='http' and scope.get('method') in ('POST','PUT','PATCH','DELETE'))
    async def __call__(self,scope,receive,send):
        if scope.get('path') in ('/v1/images/generations','/v1/images/edits') and scope.get('method') == 'POST':
            token = chat_image.set((b'x-amsi-chat-image', b'1') in scope.get('headers', ()))
            try: return await self.app(scope,receive,send)
            finally: chat_image.reset(token)
        if scope['type'] not in ('http','websocket') or not self.heavy(scope):return await self.app(scope,receive,send)
        try:
            if scope.get('path')=='/unload':
                with self.host.idle_access():
                    return await self.app(scope,receive,send)
            claim=self.host.acquire()
        except GenerationError as error:
            if scope['type']=='websocket':return await send({'type':'websocket.close','code':1013,'reason':error.message})
            data=json.dumps({'error':error.public()}).encode()
            await send({'type':'http.response.start','status':409,'headers':[(b'content-type',b'application/json'),(b'retry-after',b'1'),(b'content-length',str(len(data)).encode())]})
            return await send({'type':'http.response.body','body':data})
        token=_request_host.set(self.host)
        audio_token = None
        if scope["type"] == "http" and scope.get("path", "").startswith(("/v1/audio/", "/audio/")):
            audio_token = _audio_receive.set(receive)
        try:
            with self.host.models.scope() if self.host.models else nullcontext():
                return await self.app(scope,receive,send)
        finally:
            if audio_token is not None:
                _audio_receive.reset(audio_token)
            _request_host.reset(token)
            claim.close()


def _install_audio_cancellation(audio):
    """mlx-vlm 0.8.6 only observes disconnects after streaming starts, not during queue waits."""
    async def watch(receive, handle):
        # Both call sites have consumed the entire upload. Stop before StreamingResponse takes over.
        try:
            message = await receive()
        except OSError:
            handle.cancel()
        else:
            if message["type"] == "http.disconnect":
                handle.cancel()

    def observe(original):
        @functools.wraps(original)
        async def wait(handle):
            receive = _audio_receive.get()
            listener = asyncio.create_task(watch(receive, handle)) if receive is not None else None
            try:
                try:
                    return await original(handle)
                finally:
                    if listener is not None:
                        listener.cancel()
                        await asyncio.gather(listener, return_exceptions=True)
            except asyncio.CancelledError:
                # The worker retains its own claim until its current MLX operation finishes.
                handle.cancel()
                raise
        return wait

    audio._collect_audio_handle = observe(audio._collect_audio_handle)
    audio._wait_until_ready = observe(audio._wait_until_ready)

def _synchronize():
    try:
        import mlx.core as mx
        mx.synchronize()
    except ImportError:pass

def _sync_wrapper(original,host,*,audio=False):
    @functools.wraps(original)
    def wrapped(*args,**kwargs):
        if exclusive_owner.get():return original(*args,**kwargs)
        options = {"audio_request": args[0] if args else kwargs.get("request")} if audio else {}
        scope = host.models.scope(**options) if host.models else nullcontext()
        with host.acquire(), scope, guarded(host.models.guard()) if host.models else nullcontext():
            try:return original(*args,**kwargs)
            finally:_synchronize()
    return wrapped

def unload_idle_host_models():
    """Caller owns the exclusive cross-process lease; never unload live host work."""
    if _MANAGER is None:return
    if not _MANAGER.idle():
        raise GenerationError('compute_busy','Host inference still owns its model; wait for completion.',status=409)
    app=importlib.import_module('mlx_vlm.server.app')
    unloaded=app.unload_model_sync()
    _synchronize()
    return bool(unloaded)

def loaded_providers():
    """Cheap dashboard snapshot. Only expose observed library names, never request metadata."""
    models = _MANAGER.models if _MANAGER else None
    if models is None:
        return {}
    with models.lock:
        result = {kind: item["provider"] for kind, item in models.models.items() if item.get("provider")}
        if models.translation_provider:
            result["omni"] = models.translation_provider
        return result


def _install_provider_metrics(app):
    # mlx-vlm registers its authenticated /metrics handlers before the overlay's routes.
    original = app._server_runtime_snapshot

    def snapshot(*args, **kwargs):
        return {**original(*args, **kwargs), "loaded_providers": loaded_providers()}

    app._server_runtime_snapshot = snapshot


def memory_status():
    host=_MANAGER
    models=host.models if host else None
    status=(models.budget if models else memory_budget()).status()
    status.update(mlx_usage(),idle_timeout_seconds=IDLE_TIMEOUT_SECONDS,active_count=0,idle_seconds=None,loaded_models=[])
    if models:
        with models.lock:
            status['idle_seconds']=max(0,int(models.clock()-models.last_used))
            status['active_count']=max(sum(bool(work.groups) for work in models.work),len(models.rows))
            status['waiting_count']=models.waiting
            status['loaded_models']=[dict(kind=group,model=Path(str(entry['identity'][0])).name,
                                           provider=entry.get('provider'),
                                           selection=entry.get('selection'),
                                           idle_seconds=max(0,int(models.clock()-entry['touched'])),
                                           cache_budget_bytes=entry.get('cache_budget_bytes',0),
                                           **entry['estimate']) for group,entry in models.models.items()]
            managers=[entry['apc'] for entry in models.models.values() if entry.get('apc')]
        status['prefix_cache_bytes']=sum(manager.resident_bytes() for manager in managers)
        if host.active:
            status['active_count']=max(1,status['active_count'])
    return status

@contextmanager
def command_draft(model):
    """Only prepare a hint from a resident, unused model. Never load a model for a partial."""
    models = _MANAGER.models if _MANAGER else None
    if models is None:
        yield False
        return
    with models.scope():
        with models.lock:
            entry = models.models.get("text_generation")
            eligible = (entry is not None and entry["identity"][0] == model
                        and not models.in_use("text_generation"))
            if eligible:
                models.pin("text_generation")
        yield eligible


def notify_translation(resident, engine=None):
    models=_MANAGER.models if _MANAGER else None
    if models:
        with models.lock:
            if not resident:
                models.translation_provider = None
            elif engine is not None:
                models.translation_provider = loaded_provider((getattr(engine, "model", None),))
            if models.translation_resident != resident:
                models.translation_resident=resident
                models.changed.set()

@contextmanager
def image_memory(args, *, handoff=False):
    """Runs on the Images worker for the entire synchronized operation."""
    host=_MANAGER
    if host is None:
        yield
        return
    request,width,height=args[:3]
    count=int(getattr(request,'n',1))
    pixels=int(width)*int(height)
    if pixels<=0 or count<1:
        raise GenerationError('memory_estimate_unknown','Positive image dimensions and count are required.',status=409)
    # The pinned handler generates sequentially, then retains all encoded results.
    size=max(64*MIB,pixels*(1024+8*count))
    # A paired Mac may own both models. Retire only on the executing Mac, inside the image lease.
    if handoff:
        host.models.retire('text_generation')
        with host.models.lock:
            if 'text_generation' in host.models.models:
                raise GenerationError('compute_busy','The chat model is still in use.',status=409)
    try:
        with host.models.scope(),host.models._reserve('image-request',size),guarded(host.models.guard()):
            yield
    finally:
        if handoff:
            for group in ('image_generation','image_edit'):
                host.models.retire(group)

class _AudioCleanup:
    def __init__(self, models, group, cutoff):
        self.models, self.group, self.cutoff = models, group, cutoff
        self.unloaded = False

    def run(self):
        self.unloaded = self.models.retire(self.group, self.cutoff)


def _retire_group(models, group, cutoff):
    if group in {"image_generation", "image_edit"}:
        if exclusive_owner.get():
            return models.retire(group,cutoff)
        images = importlib.import_module("nativ_image_execution")
        if images.has_active_work():
            return False
        return images.retire_idle_image(models.retire, group, cutoff)
    if group in {"tts", "stt", "audio", "audio_diarization", "audio_speaker_embedding"}:
        app = importlib.import_module("mlx_vlm.server.app")
        queue = app.runtime.audio_queue
        if queue is not None and not queue.is_worker_thread():
            with queue._admission:
                if queue._outstanding:
                    return False
            cleanup = _AudioCleanup(models, group, cutoff)
            handle = queue.submit(kind="tts", model_name="", payload=cleanup)
            while True:
                chunk = handle.result_queue.get()
                if chunk.kind == "error":
                    raise chunk.error
                if chunk.kind == "done":
                    return cleanup.unloaded
    return models.retire(group, cutoff)


def _unload_idle(host, *, due=False, pressure=False):
    split_released = False
    if not due:
        import nativ_cluster
        split_released = nativ_cluster.release_split_backend(idle_only=True)
    models = host.models
    with models.lock:
        translate = models.translation_resident
    if translate:
        from .peer_translation import unload_idle
        split_released = unload_idle(force=not due or pressure) or split_released
    cutoff = models.clock() - IDLE_TIMEOUT_SECONDS if due and not pressure else None
    with models.lock:
        candidates = sorted((group for group, entry in models.models.items()
                             if cutoff is None or entry["touched"] <= cutoff),
                            key=lambda group: models.models[group]["touched"])
    if not candidates:
        return bool(split_released)
    # Share the host lease when a different model is working. An exclusive
    # translate/media/cluster worker retains its own cleanup boundary.
    with host.acquire():
        released = split_released
        for group in candidates:
            if not models.in_use(group):
                released = _retire_group(models, group, cutoff) or released
        return bool(released)


def _watch_idle(host, stop):
    models = host.models
    while not stop.is_set():
        # Clear before taking the snapshot. A load occurring after the snapshot
        # wakes the empty-host wait and shutdown always sets the same event.
        models.changed.clear()
        if stop.is_set():
            return
        with models.lock:
            oldest = min((entry["touched"] for entry in models.models.values()), default=None)
            translate = models.translation_resident
        if oldest is None and not translate:
            models.changed.wait()
            continue
        try:
            pressure = (models.pressure_sample() or {}).get("pressure") in {"warning", "critical"}
            remaining = oldest + IDLE_TIMEOUT_SECONDS - models.clock() if oldest is not None else 30
            if pressure or remaining <= 0 or translate:
                _unload_idle(host, due=True, pressure=pressure)
        except GenerationError:
            pass
        except Exception:
            logging.getLogger(__name__).exception("Idle model cleanup failed")
        with models.lock:
            oldest = min((entry["touched"] for entry in models.models.values()), default=None)
        if oldest is not None:
            remaining = oldest + IDLE_TIMEOUT_SECONDS - models.clock()
            with models.lock:
                interval = 2 if models.work or models.rows else 30
            models.changed.wait(min(interval, remaining) if remaining > 0 else min(interval, 15))
        elif translate:
            models.changed.wait(30)


def _require_memory_key(request):
    from fastapi import HTTPException
    key=os.environ.get('MLX_VLM_SERVER_API_KEY') or os.environ.get('NATIV_GENERATION_API_KEY')
    if not key:
        raise HTTPException(503,'Memory management authentication is unavailable.')
    supplied=request.headers.get('authorization','').encode('utf-8')
    if not hmac.compare_digest(supplied,('Bearer '+key).encode('utf-8')):
        raise HTTPException(401,'A valid server bearer credential is required.')

def _install_memory_routes(base,host):
    from fastapi import Request
    globals()['Request']=Request
    @base.app.get('/v1/amsi/memory',include_in_schema=False)
    async def memory(request:Request):
        _require_memory_key(request)
        return await _original_to_thread(memory_status)

    @base.app.post('/v1/amsi/unload-idle',include_in_schema=False)
    async def unload(request:Request):
        _require_memory_key(request)
        unloaded=await _original_to_thread(_unload_idle,host)
        return dict(await _original_to_thread(memory_status),unloaded=unloaded)

    original=base.app.router.lifespan_context
    @asynccontextmanager
    async def lifespan(app):
        stop=threading.Event()
        async with original(app):
            task=asyncio.create_task(_original_to_thread(_watch_idle,host,stop))
            try:yield
            finally:
                stop.set()
                host.models.changed.set()
                await task
    base.app.router.lifespan_context=lifespan

def configure_admission(admission):
    if _MANAGER is not None:
        with _MANAGER.lock:
            if _MANAGER.active:raise RuntimeError('Cannot replace admission during active host work')
            _MANAGER.admission=admission

def install(base):
    global _MANAGER
    if _MANAGER is not None:return _MANAGER
    path=Path(os.environ.get('NATIV_COMPUTE_LEASE_PATH','~/Library/Application Support/io.github.charafchnioune.nativ/compute-admission.lock')).expanduser()
    admission=ComputeAdmission(path)
    borrowed=None
    if os.environ.get('NATIV_PRIVATE_TRANSLATION_RUNTIME')=='1' and os.environ.get('NATIV_INHERITED_COMPUTE_FD')=='0':
        # Native Process dup2s its actual lease description to stdin, not a guessed PID/path.
        try:
            actual=os.fstat(0);expected=os.stat(admission.path)
            if (actual.st_dev,actual.st_ino)!=(expected.st_dev,expected.st_ino):raise ValueError()
            # Reassert the inherited open-description lock; an arbitrary stdin
            # file with the same inode cannot bypass an existing exclusive owner.
            fcntl.flock(0,fcntl.LOCK_EX|fcntl.LOCK_NB)
            borrowed=0
        except (OSError,ValueError):raise RuntimeError('Private Translate requires its inherited compute lease') from None
    if str(base.__version__)!='0.8.6':raise RuntimeError('Host compute hooks require qualification for this mlx-vlm version')
    host=HostAdmission(admission,borrowed_fd=borrowed,models=ModelMemory(memory_budget()));_MANAGER=host
    host.models.retire_on_owner=_retire_group
    base.app.add_middleware(HostAdmissionMiddleware,host=host)
    async def protected_to_thread(func,*args,**kwargs):
        current=_request_host.get()
        if current is None:return await _original_to_thread(func,*args,**kwargs)
        return await scoped_to_thread(current,func,*args,**kwargs)
    asyncio.to_thread=protected_to_thread
    generation=importlib.import_module('mlx_vlm.server.generation')
    automatic_output.install(generation, importlib.import_module("mlx_vlm.server.request_normalization"))
    cls=generation.ResponseGenerator
    cls._initialize_model=_sync_wrapper(cls._initialize_model,host)
    original_collect=cls._collect_pending_requests
    original_step=cls._step
    def step(self,*args,**kwargs):
        monitor=getattr(self,'_nativ_pressure_guard',None)
        if monitor is None:return original_step(self,*args,**kwargs)
        with guarded(monitor):
            check_loading_memory()
            return original_step(self,*args,**kwargs)
    cls._step=step
    original_diffusion=cls._generate_diffusion
    def diffusion(self,*args,**kwargs):
        iterator=original_diffusion(self,*args,**kwargs)
        try:
            while True:
                with guarded(self._nativ_pressure_guard):
                    check_loading_memory()
                    try:value=next(iterator)
                    except StopIteration:return
                yield value
        finally:
            iterator.close()
    cls._generate_diffusion=diffusion
    def collect(self,*args,**kwargs):
        active=kwargs.get('active',False)
        if not active and not getattr(self,'_nativ_suspended',False):
            if not getattr(self,'_nativ_batch_scheduler',False):
                # Diffusion retains a paused iterator after its HTTP reader detaches.
                sessions=getattr(self,'_nativ_diffusion_sessions',{})
                sessions={key:session for key,session in sessions.items() if not session.finished and session.error is None}
                self._nativ_diffusion_sessions=sessions
                host.models.reconcile_rows(self,set(sessions))
            existing=getattr(self,'_nativ_compute_claim',None)
            if existing and not getattr(self,'_nativ_diffusion_sessions',{}):
                _synchronize();existing.close();self._nativ_compute_claim=None
                self._nativ_pressure_guard=None
        if kwargs.get('active',False) and getattr(self,'_nativ_compute_claim',None) is None:
            self._nativ_compute_claim=host.acquire()
        pending,stop=original_collect(self,*args,**kwargs)
        waiting=getattr(self,'_nativ_waiting_rows',None)
        if waiting is None:
            waiting=self._nativ_waiting_rows=PendingRows(host.models)
        pending=waiting.take(pending,kwargs.get('capacity'))
        if pending and getattr(self,'_nativ_compute_claim',None) is None:
            try:self._nativ_compute_claim=host.acquire()
            except GenerationError as error:
                for request,_ in pending:waiting.reject(request,error)
                return [],stop
        accepted=[]
        for request,deadline in pending:
            try:
                if getattr(self,'_nativ_pressure_guard',None) is None:
                    self._nativ_pressure_guard=host.models.guard()
                host.models.reserve_row(self,request)
            except GenerationError as error:
                stopped=[*getattr(self,'_nativ_paused_rows',()),*getattr(self,'_nativ_diffusion_sessions',{}).values()]
                waiting.defer(request,deadline,error,paused=[session for session in stopped if session.paused])
                continue
            if request.session is not None and not getattr(self,'_nativ_batch_scheduler',False):
                sessions=getattr(self,'_nativ_diffusion_sessions',{})
                sessions[id(request.session)]=request.session
                self._nativ_diffusion_sessions=sessions
            accepted.append(request)
        return accepted,stop
    cls._collect_pending_requests=collect
    original_schedule=cls._schedule_continuations
    def schedule(self,*args,**kwargs):
        suspended=args[1] if len(args)>1 else kwargs.get('suspended',{})
        groups=args[0] if args else kwargs.get('groups',{})
        self._nativ_batch_scheduler=True
        self._nativ_paused_rows=suspended
        def finish():
            self._nativ_suspended=bool(suspended)
            live={id(info['rqueue']) for _,active in groups.values() for info in active.values()}
            live.update(id(session) for session in suspended)
            host.models.reconcile_rows(self,live)
        if not suspended:
            result=original_schedule(self,*args,**kwargs)
            finish()
            return result
        try:claim=host.acquire()
        except GenerationError:return None  # paused internal continuations wait behind exclusive work
        try:
            result=original_schedule(self,*args,**kwargs)
            finish()
            if any(active for _,active in groups.values()) and getattr(self,'_nativ_compute_claim',None) is None:
                self._nativ_compute_claim=host.acquire()
            return result
        finally:claim.close()
    cls._schedule_continuations=schedule
    original_run=cls._run
    def run(self):
        try:return original_run(self)
        finally:
            waiting=getattr(self,'_nativ_waiting_rows',None)
            if waiting:waiting.close()
            host.models.reconcile_rows(self,set())
            claim=getattr(self,'_nativ_compute_claim',None)
            if claim:_synchronize();claim.close();self._nativ_compute_claim=None
    cls._run=run
    for module_name,names in [('audio',('_run_tts_request','_run_stt_request')),('audio_realtime',('run_request',)),('audio_speakers',('run_request',)),('audio_diarized',('run_request',))]:
        module=importlib.import_module('mlx_vlm.server.'+module_name)
        for name in names:
            if not hasattr(module,name):raise RuntimeError('Pinned host inference contract changed: '+module_name+'.'+name)
            setattr(module,name,_sync_wrapper(protect_audio(getattr(module,name),host.models),host,
                                              audio=module_name == "audio"))
    install_embeddings(importlib.import_module('mlx_vlm.server.embeddings'),host.models)
    audio=importlib.import_module('mlx_vlm.server.audio')
    install_dictation_task(audio)
    _install_audio_cancellation(audio)
    for name in ('check_cancelled','emit_data'):
        original=getattr(audio.AudioInferenceRequest,name)
        @functools.wraps(original)
        def guarded_audio(self,*args,_original=original,**kwargs):
            check_loading_memory()
            return _original(self,*args,**kwargs)
        setattr(audio.AudioInferenceRequest,name,guarded_audio)
    original_tts=audio._run_tts_request
    def tts_or_cleanup(request):
        if isinstance(request.payload,_AudioCleanup):
            return request.payload.run()
        return original_tts(request)
    audio._run_tts_request=tts_or_cleanup
    meshes=importlib.import_module('mlx_vlm.server.meshes')
    mesh_class=getattr(meshes,'MeshJobManager',None) or getattr(meshes,'MeshJobStore',None)
    if mesh_class is None:
        mesh_class=next((value for value in vars(meshes).values() if isinstance(value,type) and hasattr(value,'submit') and hasattr(value,'_run') and hasattr(value,'retrieve')),None)
    if mesh_class is None:raise RuntimeError('Pinned mesh worker contract changed')
    mesh_class._run=_sync_wrapper(mesh_class._run,host)
    app=importlib.import_module('mlx_vlm.server.app')
    host.models.install(app)
    _install_provider_metrics(app)
    set_allocator_limits(host.models.budget)
    original_cached=app.get_cached_model
    app.get_cached_model=_sync_wrapper(original_cached,host)
    base.get_cached_model=app.get_cached_model
    _install_memory_routes(base,host)
    from fastapi import Request,HTTPException
    globals()['Request']=Request
    @base.app.post('/v1/generation/prepare-compute',include_in_schema=False)
    async def prepare_compute(request:Request):
        require=getattr(base,'_require_management_api_key',None)
        if require is None:raise HTTPException(503,'Compute preparation authentication is unavailable')
        require(request)
        try:
            binding=json.loads(admission.path.read_text())
            if binding.get('owner')!='native-translation' or binding.get('nonce')!=request.headers.get('x-nativ-compute-lease'):raise ValueError()
            check=admission.try_acquire('compute-proof-check')
            if check is not None:check.close();raise ValueError()
        except (OSError,ValueError):raise HTTPException(409,'Acquire the native compute lease before preparing idle models') from None
        images=None
        try:
            images=importlib.import_module('nativ_image_execution')
            if images.has_active_work():raise HTTPException(409,'Image inference is still active')
        except ImportError:pass
        try:
            if images is not None:await _original_to_thread(images.unload_idle_images)
        except ImportError:pass
        await _original_to_thread(unload_idle_host_models)
        return {'status':'idle_models_released'}
    return host
