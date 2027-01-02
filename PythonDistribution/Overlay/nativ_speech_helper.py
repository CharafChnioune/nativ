"""Speech helper for Live Translate: an LFM3 speech model on MLX behind the loopback protocol the app speaks.

    python3 -I -B -m nativ_speech_helper --model <folder>

The app starts one helper per translation session and stops it afterwards. The bearer key arrives in
NATIV_SPEECH_KEY. The loopback port goes to stderr; the first real utterance loads the model on the worker.

Routes: GET /health; WebSocket /v1/realtime, one utterance per socket, speech in and translated text (and
speech, when asked) out, or a "no_speech" answer when Silero VAD hears no speech in it; POST /tts, text in and
float32 PCM out. Nothing is logged or stored.
"""
import argparse
import asyncio
import base64
import binascii
import gc
import hmac
import json
import os
import secrets
import socket
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import mlx.core as mx
import numpy as np
import uvicorn
from starlette.applications import Starlette
from starlette.responses import JSONResponse, Response, StreamingResponse
from starlette.routing import Route, WebSocketRoute
from starlette.websockets import WebSocketDisconnect

from nativ_generation import inference
from nativ_generation.contracts import GenerationError
from nativ_generation.memory import IDLE_TIMEOUT_SECONDS, MemoryGuard, checkpoint_estimate, memory_budget
from nativ_generation.model_memory import set_allocator_limits

INPUT_RATE, OUTPUT_RATE = 16000, 24000
MAX_INPUT_BYTES = 30 * INPUT_RATE * 2  # the app sends at most 12 seconds per utterance
MAX_SLOTS = 512  # text tokens plus speech frames in one answer; 512 speech frames are 41 seconds
LEAD = 0.5  # seconds of speech the helper may be ahead of the listener
SEED = 42  # the same seed every turn keeps a voice the same from one sentence to the next
VOICES = ("female", "male")
VAD = Path(__file__).with_name("nativ_speech_vad")  # Silero VAD for mlx-audio, 2 MB; its README says where from
# The language names the model's speech prompt was trained with, by the code the app sends.
SPEECH_LANGUAGES = {
    "ar": "Arabic", "da": "Danish", "de": "German", "el": "Greek", "en": "American English",
    "en-us": "American English", "en-gb": "British English", "fi": "Finnish", "fr": "French", "he": "Hebrew",
    "it": "Italian", "ja": "Japanese", "ko": "Korean", "nl": "Dutch", "pl": "Polish", "pt": "Portuguese",
    "es": "Spanish", "sv": "Swedish", "tr": "Turkish", "zh": "Chinese",
}


class Pace:
    """Send speech at the tempo it is heard, LEAD seconds ahead.

    The model speaks about six times faster than real time, and the app keeps at most two seconds of speech
    in transit. Sent at full speed, a sentence failed as soon as the app paused for a third of a second
    (measured in the app: one of two turns).
    """

    def __init__(self):
        self.sent, self.start = 0.0, None

    async def wait(self, seconds):
        now = time.monotonic()
        if self.start is None:
            self.start = now
        early = self.sent - LEAD - (now - self.start)
        if early > 0:
            await asyncio.sleep(early)
        self.sent += seconds


class SpeechDecoder:
    """Turn speech frames into samples while they are still being generated.

    The codec only looks back, so a decode of the frames so far gives the samples that a decode of the whole
    sentence gives. Only the last frame is not final yet, because its overlap is incomplete: it waits for
    the next decode. Measured with LFM3-Omni: bit-identical to one decode at the end.
    """

    STEP = 3  # frames per decode: 0.24 s of speech each time, and decoding stays near a tenth of the work
    # Measured: a decode of fewer than 17 frames rounds the same frames differently, which would be heard
    # as a step where two decodes meet. Short starts are therefore padded with copies of the last frame.
    MINIMUM = 24

    def __init__(self, codec):
        self.codec, self.frames, self.sent = codec, [], 0

    def _decode(self, upto):
        frames = self.frames + self.frames[-1:] * (self.MINIMUM - len(self.frames))
        audio = np.asarray(self.codec.decode(mx.stack(frames, axis=-1)).astype(mx.float32))
        hop = len(audio) // len(frames)
        samples = audio[self.sent * hop:upto * hop]
        self.sent = upto
        return np.clip(np.nan_to_num(samples), -1, 1)

    def push(self, codes):
        """Samples that became final with this frame, or None."""
        self.frames.append(codes)
        return self._decode(len(self.frames) - 1) if len(self.frames) - 1 - self.sent >= self.STEP else None

    def finish(self):
        return self._decode(len(self.frames)) if self.sent < len(self.frames) else None


class Engine:
    """The model. Every method runs on the one worker thread, so all MLX work stays on a single thread."""

    def __init__(self, folder):
        from mlx_audio.vad import load as load_vad
        from mlx_vlm.utils import load

        self.vad = load_vad(VAD)
        self.model, self.processor = load(folder, lazy=False, trust_remote_code=False)
        self.codec = self.model.codec()  # a model without its speech codec fails here, not mid-sentence
        self.tokenizer = self.processor.tokenizer
        config = self.model.config
        self.speech_end = config.audio_eos_code
        self.stops = {*np.atleast_1d(config.eos_token_id).tolist(), config.text_end_token_id}

    def hears(self, clip):
        """Whether an utterance holds speech, by Silero's own rule in mlx-audio: `get_speech_timestamps` with the
        model's defaults finds at least 250 ms that start at 0.5 and stay above 0.35.

        The app's WebRTC detector also opens turns on room sounds, and the model made up a sentence for each
        (2026-12-09). One 32 ms window at 0.5 was not enough in the installed app: in a quiet room 3 of about 12
        turns from room sound still passed and were spoken. Measured: noise, hum, typing and knocks stay at 0.06
        or below; 11 short words at -40 dBFS and louder, and every sentence, pass; 64 ms of a voice does not.
        """
        return clip.size > 0 and bool(self.vad.get_speech_timestamps(clip, sample_rate=INPUT_RATE))

    def _prompt(self, messages, clip=None, *, tools=None):
        options = {"tools": tools} if tools else {}
        text = self.tokenizer.apply_chat_template(messages, tokenize=False, add_generation_prompt=True, **options)
        clips = clip if isinstance(clip, list) or clip is None else [clip]
        inputs = dict(self.processor(text=text, audio=clips or None))
        ids = inputs.pop("input_ids")
        inputs.pop("attention_mask", None)
        return ids, {name: value for name, value in inputs.items() if value is not None}

    def respond(self, instructions, clip, speak, limit, stop):
        """One interpreted utterance: ("text", piece) and ("audio", samples), then ("done", completed)."""
        messages = [{"role": "system", "content": instructions}] if instructions else []
        ids, inputs = self._prompt([*messages, {"role": "user", "content": [{"type": "audio"}]}], clip)
        yield from self._generate(ids, inputs, speak, limit, stop)

    def conversation(self, messages, clips, tools, speak, limit, stop):
        """Use the installed Omni template, preserving the order of earlier user audio."""
        ids, inputs = self._prompt(messages, clips, tools=tools)
        if ids.size > 32768:
            raise GenerationError("context_limit", "Start a shorter voice conversation.", status=413)
        yield from self._generate(ids, inputs, speak, limit, stop)

    def _generate(self, ids, inputs, speak, limit, stop):
        mx.random.seed(SEED)
        decoder, tokens, sent, last = SpeechDecoder(self.codec), [], "", None
        for last, codes in self.model.stream_slots(
            ids, max_tokens=limit, generation_mode="interleaved" if speak else "text", temperature=0.0,
            **self.model.audio_sampling, **inputs,
        ):
            if getattr(self, "memory_guard", None) is not None:
                self.memory_guard.check()
            if stop.is_set():
                return
            if codes is None:
                tokens.append(last)
                text = self.tokenizer.decode(tokens, skip_special_tokens=True).lstrip()
                # A token can end halfway through a character; wait for the rest of it.
                if text.startswith(sent) and len(text) > len(sent) and not text.endswith("�"):
                    yield "text", text[len(sent):]
                    sent = text
            elif codes[0].item() != self.speech_end and (samples := decoder.push(codes)) is not None:
                yield "audio", samples
        if (samples := decoder.finish()) is not None:
            yield "audio", samples
        mx.clear_cache()
        yield "done", last in self.stops

    def speak(self, text, language, voice, limit, seed, stop):
        """Speech for a text, in float32 samples."""
        system = f"Perform TTS in {SPEECH_LANGUAGES[language.lower()]} using a {voice} voice."
        ids, inputs = self._prompt([{"role": "system", "content": system}, {"role": "user", "content": text}])
        mx.random.seed(seed)
        decoder = SpeechDecoder(self.codec)
        for _, codes in self.model.stream_slots(
            ids, max_tokens=limit, generation_mode="audio", **self.model.audio_sampling, **inputs
        ):
            if getattr(self, "memory_guard", None) is not None:
                self.memory_guard.check()
            if stop.is_set() or codes is None or codes[0].item() == self.speech_end:
                break
            if (samples := decoder.push(codes)) is not None:
                yield samples
        if not stop.is_set() and (samples := decoder.finish()) is not None:
            yield samples
        mx.clear_cache()


class SpeechResident:
    """Owns the warmed engine and its RAM claim on the single speech executor."""

    def __init__(self, folder, *, budget=None, factory=Engine, clock=time.monotonic):
        self.folder = folder
        self.budget = budget if budget is not None else memory_budget()
        self.factory = factory
        self.clock = clock
        self.last_used = clock()
        self.engine = self.reservation = self.estimate = None

    def ready(self):
        guard = MemoryGuard(read=self.budget.read, strict=True)
        if self.engine is None:
            # The input protocol is bounded to 32 KiB of text plus the generated
            # slots. UTF-8 bytes bound input tokens even for byte-fallback tokenizers.
            estimate = checkpoint_estimate(self.folder, "translation", context_tokens=32768 + MAX_SLOTS)
            vad = checkpoint_estimate(VAD, "vad")
            reserved = self.budget.reserve("translation", estimate["estimated_bytes"] + vad["estimated_bytes"])
            try:
                before = mx.get_active_memory()
                engine = self.factory(self.folder)
                mx.synchronize()
                guard.check()
                self.budget.validate(self.budget.status(), 0)
                resident = min(estimate["weights_bytes"] + vad["weights_bytes"], max(0, mx.get_active_memory() - before))
                reserved.mark_resident(resident)
            except BaseException:
                reserved.close()
                raise
            self.engine, self.reservation, self.estimate = engine, reserved, estimate
        else:
            self.budget.validate(self.budget.status(), 0)
        self.engine.memory_guard = guard
        self.last_used = self.clock()
        return self.engine

    def finish(self):
        mx.synchronize()
        self.last_used = self.clock()

    def hears(self, clip):
        try:
            return self.ready().hears(clip)
        finally:
            self.finish()

    def interpret(self, engine, instructions, clip, speak, limit, stop, *, task=None):
        # Both routes call this on the speech worker, after VAD and RAM admission.
        # Fixed voice retains its separate /tts step and the user's chosen voice.
        selected = inference.for_translation(task, self.estimate, instructions, limit)
        if selected is None:
            yield from engine.respond(instructions, clip, speak, limit, stop)
        else:
            yield from selected.run(engine, instructions, clip, speak, limit, stop)

    def respond(self, *args, task=None):
        try:
            yield from self.interpret(self.ready(), *args, task=task)
        finally:
            self.finish()

    def speak(self, *args):
        try:
            yield from self.ready().speak(*args)
        finally:
            self.finish()

    def unload_if_idle(self):
        if self.engine is not None and self.clock() - self.last_used >= IDLE_TIMEOUT_SECONDS:
            mx.synchronize()
            self.engine = None
            gc.collect()
            mx.clear_cache()
            self.reservation.close()
            self.reservation = self.estimate = None


def stream(worker, produce):
    """Run a generator on the model thread and hand its items to the event loop. Closing it stops the model."""

    async def items():
        loop, queue, stop = asyncio.get_running_loop(), asyncio.Queue(), threading.Event()

        def run():
            try:
                for item in produce(stop):
                    loop.call_soon_threadsafe(queue.put_nowait, item)
            except Exception as error:  # noqa: BLE001 - handed to the route, which answers with an error
                loop.call_soon_threadsafe(queue.put_nowait, error)
            loop.call_soon_threadsafe(queue.put_nowait, None)

        worker.submit(run)
        try:
            while (item := await queue.get()) is not None:
                if isinstance(item, Exception):
                    raise item
                yield item
        finally:
            stop.set()

    return items()


def create_app(engine, worker, key):
    def allowed(connection):
        # No browser may talk to the helper, with or without the key.
        given = connection.headers.get("authorization", "")
        return "origin" not in connection.headers and hmac.compare_digest(given.encode(), f"Bearer {key}".encode())

    async def health(request):
        return JSONResponse({"status": "ok"}) if allowed(request) else Response(status_code=401)

    async def tts(request):
        if not allowed(request):
            return Response(status_code=401)
        try:
            body = await request.json()
            text, language, voice = body["input"], body.get("lang") or "en", body.get("voice") or VOICES[0]
            limit, seed = body.get("n_predict", MAX_SLOTS), body.get("seed", SEED)
            valid = (
                isinstance(text, str) and text.strip() and len(text.encode()) <= 32768
                and isinstance(language, str) and language.lower() in SPEECH_LANGUAGES and voice in VOICES
                and type(limit) is int and 1 <= limit <= MAX_SLOTS and type(seed) is int and 0 <= seed < 2**32
                and body.get("response_format") == "pcm"
            )
        except (ValueError, KeyError, TypeError, AttributeError):
            valid = False
        if not valid:
            return JSONResponse({"error": "invalid speech request"}, status_code=400)
        if isinstance(engine, SpeechResident):
            try:
                await asyncio.wrap_future(worker.submit(engine.ready))
            except GenerationError as error:
                return JSONResponse({"error": error.public()}, status_code=error.status)
        chunks = stream(worker, lambda stop: engine.speak(text, language, voice, limit, seed, stop))

        async def samples():
            pace = Pace()
            async for chunk in chunks:
                await pace.wait(len(chunk) / OUTPUT_RATE)
                yield chunk.astype("<f4").tobytes()

        return StreamingResponse(samples(), media_type=f"audio/pcm;rate={OUTPUT_RATE};encoding=float;bits=32")

    async def realtime(websocket):
        if not allowed(websocket):
            await websocket.close(code=1008)
            return
        await websocket.accept()
        session = {
            "type": "realtime", "instructions": "", "output_modalities": ["text"], "max_output_tokens": MAX_SLOTS,
            "audio": {"input": {"format": {"type": "audio/pcm", "rate": INPUT_RATE}},
                      "output": {"format": {"type": "audio/pcm", "rate": OUTPUT_RATE}}},
        }
        heard, committed = bytearray(), False
        task = None

        async def fail(message, kind="invalid_request_error"):
            await websocket.send_json({"type": "error", "error": {"type": kind, "message": message}})

        try:
            await websocket.send_json({"type": "session.created", "session": session})
            while True:
                try:
                    event = json.loads(await websocket.receive_text())
                    kind = event["type"]
                except (ValueError, KeyError, TypeError):
                    await fail("malformed event")
                    continue
                if kind == "session.update":
                    update = event.get("session") or {}
                    if not isinstance(update, dict):
                        await fail("session.update: unsupported session")
                        continue
                    instructions = update.get("instructions", session["instructions"])
                    modalities = update.get("output_modalities", session["output_modalities"])
                    limit = update.get("max_output_tokens", session["max_output_tokens"])
                    if (
                        heard or update.get("tools") or update.get("tool_choice", "none") != "none"
                        or not isinstance(instructions, str) or modalities not in (["text"], ["text", "audio"])
                        or type(limit) is not int or not 1 <= limit <= MAX_SLOTS
                    ):
                        await fail("session.update: unsupported session")
                        continue
                    session.update(instructions=instructions, output_modalities=modalities, max_output_tokens=limit)
                    task = inference.translation_task(update.get("nativ_translation"), modalities,
                                                      websocket.scope.get("amsi_translation_route", "helper"))
                    await websocket.send_json({"type": "session.updated", "session": session})
                elif kind == "input_audio_buffer.append":
                    try:
                        chunk = base64.b64decode(event.get("audio") or "", validate=True)
                    except (binascii.Error, ValueError, TypeError):
                        chunk = b""
                    if committed or not chunk or len(chunk) % 2 or len(heard) + len(chunk) > MAX_INPUT_BYTES:
                        await fail("input_audio_buffer.append: invalid or too much audio")
                        continue
                    heard += chunk
                elif kind == "input_audio_buffer.commit":
                    if committed or not heard:
                        await fail("input_audio_buffer.commit: the buffer is empty")
                        continue
                    committed = True
                    await websocket.send_json({"type": "input_audio_buffer.committed"})
                elif kind == "response.create":
                    if not committed:
                        await fail("response.create: commit audio first")
                        continue
                    clip = np.frombuffer(bytes(heard), dtype="<i2").astype(np.float32) / 32768
                    heard, committed = bytearray(), False
                    response, text, completed = "resp_" + secrets.token_hex(8), "", False
                    speak, limit = "audio" in session["output_modalities"], session["max_output_tokens"]
                    instructions, pace = session["instructions"], Pace()
                    await websocket.send_json(
                        {"type": "response.created", "response": {"id": response, "status": "in_progress"}})
                    try:
                        has_speech = await asyncio.wrap_future(worker.submit(engine.hears, clip))
                    except GenerationError as error:
                        await fail(error.message, error.code)
                        continue
                    if not has_speech:
                        await websocket.send_json({"type": "response.done", "response": {
                            "id": response, "status": "completed",
                            "status_details": {"type": "completed", "reason": "no_speech"}}})
                        continue
                    try:
                        options = {"task": task} if isinstance(engine, SpeechResident) else {}
                        async for what, value in stream(worker, lambda stop: engine.respond(
                                instructions, clip, speak, limit, stop, **options)):
                            if what == "text":
                                text += value
                                await websocket.send_json(
                                    {"type": "response.output_text.delta", "response_id": response, "delta": value})
                            elif what == "audio":
                                await pace.wait(len(value) / OUTPUT_RATE)
                                pcm = base64.b64encode((value * 32767).astype("<i2").tobytes()).decode()
                                await websocket.send_json(
                                    {"type": "response.output_audio.delta", "response_id": response, "delta": pcm})
                            else:
                                completed = value
                    except WebSocketDisconnect:
                        raise
                    except GenerationError as error:
                        await fail(error.message, error.code)
                        continue
                    except Exception:  # noqa: BLE001 - the app repeats the turn; details are not sent or logged
                        await fail("response.create: the model failed", "server_error")
                        continue
                    await websocket.send_json(
                        {"type": "response.output_text.done", "response_id": response, "text": text})
                    await websocket.send_json({"type": "response.done", "response": {
                        "id": response, "status": "completed" if completed else "incomplete"}})
                else:
                    await fail("unknown event type")
        except (WebSocketDisconnect, RuntimeError):
            pass  # the app closes the socket after every utterance

    return Starlette(routes=[
        Route("/health", health), Route("/tts", tts, methods=["POST"]), WebSocketRoute("/v1/realtime", realtime),
    ])


def exit_with_parent(parent):
    """A helper whose app died would keep gigabytes of memory, so it leaves with the app."""
    while os.getppid() == parent:
        time.sleep(1)
    os._exit(0)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--model", required=True, help="folder with the MLX model and its audio_tokenizer")
    arguments = parser.parse_args()
    key = os.environ.pop("NATIV_SPEECH_KEY", "")
    if not key:
        sys.exit("NATIV_SPEECH_KEY is not set")
    os.environ["HF_HUB_OFFLINE"] = "1"  # the model is a local folder; nothing is fetched
    threading.Thread(target=exit_with_parent, args=(os.getppid(),), daemon=True).start()
    worker = ThreadPoolExecutor(max_workers=1)
    engine = SpeechResident(arguments.model)
    worker.submit(set_allocator_limits, engine.budget).result()
    def unload_idle():
        while True:
            time.sleep(min(30, IDLE_TIMEOUT_SECONDS))
            worker.submit(engine.unload_if_idle).result()
    threading.Thread(target=unload_idle, daemon=True).start()
    listener = socket.socket()
    listener.bind(("127.0.0.1", 0))
    print(f"listening on http://127.0.0.1:{listener.getsockname()[1]}", file=sys.stderr, flush=True)
    uvicorn.Server(uvicorn.Config(
        create_app(engine, worker, key), log_level="critical", access_log=False, ws_max_size=1 << 20,
        timeout_graceful_shutdown=1,
    )).run(sockets=[listener])
    os._exit(0)  # no state to save, and a sentence still being generated must not keep the process alive


if __name__ == "__main__":
    main()
