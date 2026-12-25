"""One private media attempt on a paired Mac. Jobs, library and publication stay on the origin."""
from __future__ import annotations

import asyncio
import base64
import hashlib
import io
import json
from pathlib import Path
import sys
import tempfile
import threading
import uuid

from .assets import LIMITS, digest_file
from .contracts import GenerationError, ProviderContext, ProviderResult
from .repository import fingerprint


def profiles(service):
    return [p["id"] for p in service.profiles.values() if p["deployment"] == "local"
            and service.runnable(p) and service.readiness(p, local_only=True)["readiness"] == "ready"]


def network():
    # Standalone generation runtimes do not import the host networking stack.
    return getattr(sys.modules.get("nativ_peers"), "_network", None)


def select(profile, ready):
    state = network()
    if getattr(state, "starting", False) and profile["deployment"] == "local":
        raise GenerationError("peer_starting", "Checking the preferred Mac.", status=503)
    if not state or not state.enabled or profile["deployment"] != "local":
        return None
    target = state.target
    if target == "local" or (ready and target in {"auto", "split"}):
        return None
    options = [(d["catalog"]["memory"].get("capacity_bytes") or 0, k)
               for k, d in list(state.connected.items()) if target in {"auto", "split", k}
               and profile["id"] in d["catalog"]["media"]]
    if options:
        return max(options)[1]
    if target not in {"auto", "split"}:
        raise GenerationError("peer_unavailable", "This profile is unavailable on the chosen Mac.", status=409)
    return None


def execute(service, data, directory, cancel, progress):
    from nativ_video.inputs import import_original
    profile = service.profile(data["model"])
    if (profile["deployment"] != "local" or fingerprint(profile) != data.get("profile")
            or profile["id"] not in profiles(service)):
        raise GenerationError("peer_profile_unavailable", "No matching enabled MLX runtime.", status=409)
    provider = service.factory(profile, service._services(profile))
    try:
        # Validate against this Mac's profile. Never deserialize configuration, workers or paths.
        accepted = provider.normalize(data["request"])
        inputs = {}
        for i, ref in enumerate(accepted.get("inputs", [])):
            image = base64.b64decode(data["images"][i], validate=True)
            path = directory / f"reference-{i}.png"
            import_original(io.BytesIO(image), path, mime="image/png")
            inputs[ref["input_id"] + ":" + ref["role"]] = {"path": str(path)}
        job = dict(job_id=uuid.uuid4().hex, attempt_id=uuid.uuid4().hex, profile=profile, request=accepted)
        ctx = ProviderContext(output_dir=directory, cancellation=cancel, emit=progress, inputs=inputs,
                              dispatch=lambda: None, operation=lambda _: None)
        while not service._stopping.is_set():
            ctx.check_cancelled()
            lease = service.admission.try_acquire("paired-" + profile["modality"])
            if lease is None:
                ctx.wait(.25)
                continue
            with lease:
                from .host_admission import unload_idle_host_models
                try:
                    from nativ_image_execution import unload_idle_images
                except ImportError:
                    pass
                else:
                    unload_idle_images()
                unload_idle_host_models()
                ctx.compute_lease_fd = lease.file.fileno()
                result = provider.run(job, ctx)
                path = Path(result.path)
                if (path.is_symlink() or not path.resolve().is_relative_to(directory.resolve())
                        or not path.is_file() or not 0 < path.stat().st_size <= LIMITS[profile["modality"]]):
                    raise GenerationError("invalid_candidate", "The worker returned invalid output.", status=502)
                return path, digest_file(path), result.effective_parameters
        raise GenerationError("server_stopping", "This Mac is shutting down.", status=503)
    finally:
        provider.shutdown()


async def serve(app, request, send):
    from nativ_routing import read_body
    from starlette.responses import JSONResponse, StreamingResponse
    service = getattr(app.state, "nativ_generations", None)
    if service is None:
        return await JSONResponse({}, 503)(request.scope, request.receive, send)
    try:
        data = json.loads(await read_body(request))
        if not isinstance(data, dict) or not isinstance(data.get("request"), dict):
            raise ValueError()
    except (ValueError, RuntimeError):
        return await JSONResponse({}, 422)(request.scope, request.receive, send)

    def event(value):
        return json.dumps(value, separators=(",", ":"), allow_nan=False).encode() + b"\n"

    async def stream():
        cancel = threading.Event()
        latest = [None]
        def progress(stage, value, details):
            latest[0] = dict(stage=stage, progress=value)
        with tempfile.TemporaryDirectory(prefix="amsi-media-") as directory:
            task = asyncio.create_task(asyncio.to_thread(execute, service, data, Path(directory), cancel, progress))
            try:
                while not task.done():
                    if await request.is_disconnected():
                        return
                    yield event(latest[0] or {})
                    await asyncio.wait([task], timeout=.5)
                path, sha, params = task.result()
                yield event(dict(suffix=path.suffix.lower(), sha256=sha, parameters=params))
                with path.open("rb") as file:
                    while chunk := await asyncio.to_thread(file.read, 256 * 1024):
                        yield chunk
            except GenerationError as error:
                yield event({"error": error.code})
            except Exception:
                yield event({"error": "peer_generation_failed"})
            finally:
                cancel.set()
                await asyncio.shield(asyncio.gather(task, return_exceptions=True))
    response = StreamingResponse(stream(), media_type="application/octet-stream")
    return await response(request.scope, request.receive, send)


class PairedWorker:
    def __init__(self, identity):
        self.identity = identity

    def run(self, runtime_id, payload, context):
        import httpx
        state = network()
        peer = state.connected.get(self.identity) if state and state.enabled else None
        if not peer:
            raise GenerationError("peer_unavailable", "The paired Mac has disconnected.", status=503)
        profile = payload["profile"]
        request = dict(payload["request"])
        request.pop("session_id", None)
        images = [base64.b64encode(context.input_path(ref["input_id"], ref["role"]).read_bytes()).decode()
                  for ref in request.get("inputs", [])]
        data = dict(model=profile["id"], profile=fingerprint(profile), request=request, images=images)
        context.begin_dispatch()
        try:
            with httpx.Client(timeout=30, trust_env=False) as client:
                with client.stream("POST", peer["url"] + "/v1/amsi/media", json=data,
                                   headers={"authorization": "Bearer " + peer["key"]}) as response:
                    response.raise_for_status()
                    return self.receive(response.iter_bytes(), context, profile["modality"], peer)
        except (httpx.HTTPError, ValueError, OSError):
            raise GenerationError("peer_media_failed", "The paired Mac did not finish this media transfer.", status=502) from None

    def receive(self, chunks, context, modality, peer):
        buffer = b""
        for chunk in chunks:
            context.check_cancelled()
            if network().connected.get(self.identity, {}).get("key") != peer["key"]:
                raise GenerationError("peer_disconnected", "Pairing is no longer active.", status=503)
            buffer += chunk
            while b"\n" in buffer:
                line, buffer = buffer.split(b"\n", 1)
                item = json.loads(line)
                if "error" in item:
                    raise GenerationError(item["error"], "The paired Mac refused the generation.", status=409)
                if "stage" in item:
                    context.emit(item["stage"], item.get("progress"))
                if "suffix" in item:
                    if item["suffix"] not in {".mp4", ".wav", ".mp3", ".flac", ".m4a", ".ogg"}:
                        raise ValueError()
                    path = context.output_dir / ("paired" + item["suffix"])
                    digest = hashlib.sha256()
                    with path.open("xb") as file:
                        import itertools
                        for block in itertools.chain([buffer], chunks):
                            context.check_cancelled()
                            if file.tell() + len(block) > LIMITS[modality]:
                                raise ValueError()
                            file.write(block)
                            digest.update(block)
                    if digest.hexdigest() != item["sha256"]:
                        raise ValueError()
                    return ProviderResult(path, item["parameters"])
            if len(buffer) > 128 * 1024:
                raise ValueError()
        raise ValueError()
