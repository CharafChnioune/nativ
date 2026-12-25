"""One interruptible, in-memory Omni conversation belonging to a signed application."""
from __future__ import annotations

import asyncio
import base64
import contextlib
import json
import re
import secrets
import time

from .contracts import GenerationError
from .live_voice import OMNI, VARIANT, VOICES, PCM, installed, invalid, phonon
from . import peer_translation

MAX_AUDIO = 30 * 16000 * 2
MAX_HISTORY = 6


def identifier(prefix):
    return prefix + "_" + secrets.token_hex(12)


def text(value, maximum=4000):
    if not isinstance(value, str) or not value.strip() or len(value) > maximum:
        raise invalid("Invalid or oversized text.")
    return value


def functions(definitions):
    if not isinstance(definitions, list) or len(definitions) > 16:
        raise invalid("Provide at most 16 functions.")
    result = {}
    for item in definitions:
        if not isinstance(item, dict) or item.get("type") != "function":
            raise invalid("Expected a function definition.")
        fn = item.get("function", item)
        if not isinstance(fn, dict) or not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_-]{0,63}", text(fn.get("name"), 64)):
            raise invalid("Invalid function name.")
        schema = fn.get("parameters", {"type": "object", "properties": {}})
        desc = fn.get("description", "")
        if (fn["name"] in result or not isinstance(schema, dict) or schema.get("type") != "object"
                or not isinstance(schema.get("properties", {}), dict) or not isinstance(desc, str)):
            raise invalid("Use distinct function names and object parameters.")
        result[fn["name"]] = dict(type="function", function=dict(name=fn["name"], parameters=schema, description=desc))
    if len(json.dumps(result)) > 16384:
        raise invalid("Function definitions exceed 16 KiB.")
    return result


def calls_from(answer, tools):
    if "<tool_call>" not in answer:
        return []
    from mlx_vlm.tools.parsers.qwen3_coder import parse_tool_call
    blocks = re.findall(r"<tool_call>(.*?)</tool_call>", answer, flags=re.DOTALL)
    if not 1 <= len(blocks) <= 8 or len(blocks) != answer.count("<tool_call>"):
        raise invalid("Incomplete function call.", 422, "invalid_function_call")
    calls = []
    for block in blocks:
        try:
            fn = parse_tool_call(block.strip(), list(tools.values()))
            if fn["name"] not in tools or not isinstance(fn["arguments"], dict):
                raise ValueError()
            json.dumps(fn["arguments"], allow_nan=False)
        except (ValueError, KeyError, TypeError, SyntaxError, IndexError):
            raise invalid("Unknown or malformed function call.", 422, "invalid_function_call") from None
        calls.append(dict(type="function", id=identifier("call"), function=fn))
    return calls


class Conversation:
    def __init__(self, network, options, host):
        if set(options) - {"model", "voice", "instructions", "tools", "max_output_tokens",
                            "allow_local_fallback", "require_macbook_pro"}:
            raise invalid("Unsupported conversation setting.")
        self.model = options.get("model", VARIANT)
        self.voice = options.get("voice", "omni")
        self.limit = options.get("max_output_tokens", 384)
        self.instructions = options.get("instructions", "Antwoord kort en natuurlijk in het Nederlands.")
        self.tools = functions(options.get("tools", []))
        if (self.model not in (OMNI, VARIANT) or self.voice not in ("omni", *VOICES)
                or type(self.limit) is not int or not 1 <= self.limit <= 512
                or not isinstance(self.instructions, str) or len(self.instructions) > 4000):
            raise invalid("Invalid Omni model, voice, instructions or token limit.")
        self.id = identifier("session")
        self.network, self.host = network, host
        self.options = dict(id=self.id, model=self.model, voice=self.voice, host=host, model_running=False,
                            allow_local_fallback=options.get("allow_local_fallback", True),
                            require_macbook_pro=options.get("require_macbook_pro", False),
                            audio={"input": dict(PCM, sample_rate=16000), "output": PCM})
        self.queue = asyncio.Queue(96)
        self.lock = asyncio.Lock()
        self.audio = bytearray()
        self.history = []
        self.pending = {}
        self.turn = []
        self.task = self.response = None
        self.last = time.monotonic()
        self.closed = False

    async def prepare(self):
        self.folder = await asyncio.to_thread(installed, self.network, self.model)
        if self.voice in VOICES:
            await asyncio.to_thread(installed, self.network, self.voice)

    def push(self, kind, **fields):
        try:
            self.queue.put_nowait(dict(type=kind, **fields))
        except asyncio.QueueFull:
            self.closed = True
            raise invalid("Read the event stream before sending more data.", 429, "slow_client")

    async def stream(self):
        yield self.line(dict(type="session.created", session=self.options))
        while not self.closed:
            try:
                event = await asyncio.wait_for(self.queue.get(), 10)
            except TimeoutError:
                if time.monotonic() - self.last >= 900:
                    break
                event = {"type": "session.ping"}
            if event is None:
                break
            yield self.line(event)
        yield self.line({"type": "session.closed", "session_id": self.id})

    @staticmethod
    def line(event):
        return json.dumps(event, ensure_ascii=False, separators=(",", ":")).encode() + b"\n"

    async def close(self):
        self.closed = True
        if self.task and not self.task.done():
            self.task.cancel()
            await asyncio.gather(self.task, return_exceptions=True)
        self.audio.clear()
        self.turn.clear()
        self.history.clear()
        self.pending.clear()

    def discard(self, field, value):
        # A slow client may still have queued audio when it interrupts or truncates.
        for _ in range(self.queue.qsize()):
            item = self.queue.get_nowait()
            if item is None or item.get(field) != value:
                self.queue.put_nowait(item)

    async def interrupt(self, expected=None):
        if expected is not None and expected != self.response:
            raise invalid("The response ID no longer matches.", 409, "stale_response")
        if not self.task or self.task.done():
            return
        old = self.response
        self.task.cancel()
        await asyncio.gather(self.task, return_exceptions=True)
        self.discard("response_id", old)
        self.push("output_audio_buffer.cleared", response_id=old)
        self.push("response.done", response={"id": old, "status": "cancelled"})
        self.turn = []
        self.pending.clear()

    async def event(self, event):
        async with self.lock:
            if self.closed:
                raise invalid("This voice session has ended.", 409)
            self.last = time.monotonic()
            kind = event.get("type")
            if kind == "session.close":
                self.closed = True
                await self.close()
                if not self.queue.full():
                    self.queue.put_nowait(None)
            elif kind == "response.cancel":
                await self.interrupt(event.get("response_id"))
            elif kind == "conversation.item.truncate":
                if (not self.history or event.get("item_id") != self.history[-1][0]
                        or (self.task and not self.task.done())):
                    raise invalid("Only the last completed answer can be truncated.", 409)
                # No word-level timestamps: never put unheard text back into the context.
                self.history.pop()
                self.discard("item_id", event["item_id"])
                self.push("conversation.item.truncated", item_id=event["item_id"])
            elif kind == "session.update":
                patch = event.get("session")
                if not isinstance(patch, dict) or set(patch) - {"tools", "instructions"}:
                    raise invalid("Change only instructions and tools during a session.")
                if self.pending or (self.task and not self.task.done()):
                    raise invalid("Finish or interrupt the current response first.", 409)
                instructions = patch.get("instructions", self.instructions)
                if not isinstance(instructions, str) or len(instructions) > 4000:
                    raise invalid("Invalid instructions.")
                if "tools" in patch:
                    self.tools = functions(patch["tools"])
                self.instructions = instructions
                self.push("session.updated", session=self.options)
            elif kind == "input_audio_buffer.clear":
                self.audio.clear()
                self.push("input_audio_buffer.cleared")
            elif kind == "input_audio_buffer.append":
                try:
                    value = base64.b64decode(event.get("audio"), validate=True)
                except (TypeError, ValueError):
                    raise invalid("Expected base64 audio.") from None
                if not value or len(value) % 2 or len(value) + len(self.audio) > MAX_AUDIO:
                    raise invalid("Use at most 30 seconds of mono 16 kHz PCM16.")
                if not self.audio:
                    await self.interrupt()
                self.audio.extend(value)
            elif kind == "input_audio_buffer.commit":
                if not self.audio:
                    raise invalid("Append audio before committing.")
                await self.user(bytes(self.audio))
                self.audio.clear()
                self.push("input_audio_buffer.committed")
            elif kind == "conversation.item.create":
                item = event.get("item")
                if not isinstance(item, dict):
                    raise invalid("Send an item.")
                if item.get("type") == "function_call_output":
                    call_id = item.get("call_id")
                    if not isinstance(call_id, str) or call_id not in self.pending:
                        raise invalid("Unknown or already answered call.", 409, "unknown_call")
                    output = text(item.get("output"), 8192)
                    self.turn.append((dict(role="tool", tool_call_id=call_id, content=output), None))
                    del self.pending[call_id]
                else:
                    content = item.get("content")
                    if (item.get("type") != "message" or item.get("role") != "user" or not isinstance(content, list)
                            or len(content) != 1 or not isinstance(content[0], dict) or content[0].get("type") != "input_text"):
                        raise invalid("Send one user input_text item or function_call_output.")
                    await self.user(text(content[0].get("text")))
                    self.audio.clear()
                self.push("conversation.item.created", item_type=item["type"])
            elif kind == "response.create":
                options = event.get("response", {})
                if not isinstance(options, dict) or set(options) - {"tool_choice"} or options.get("tool_choice", "auto") not in ("auto", "none"):
                    raise invalid("Only auto and none are supported for tool_choice.")
                if self.task and not self.task.done():
                    raise invalid("A response is already running.", 409)
                if not self.turn or self.pending or self.audio:
                    raise invalid("Send user input or finish all outstanding calls first.", 409)
                self.response = identifier("resp")
                tools = {} if options.get("tool_choice") == "none" else self.tools
                self.task = asyncio.create_task(self.generate(self.response, tools))
            else:
                raise invalid("Unsupported conversation event.")

    async def user(self, value):
        await self.interrupt()
        self.pending.clear()
        if isinstance(value, bytes):
            self.turn = [(dict(role="user", content=[{"type": "audio"}]), value)]
        else:
            self.turn = [(dict(role="user", content=value), None)]

    def inference(self, tools, interleaved):
        import nativ_speech_helper as speech
        import numpy as np
        worker, resident = peer_translation.conversation_worker(self.folder)
        previous = [entry for _, entries in self.history for entry in entries]
        records = previous + self.turn
        system = self.instructions
        if interleaved:
            system = "Respond with interleaved text and audio. " + system
        elif tools:
            system += " Use the supplied functions when needed. Never invent their results."
        else:
            system = ("Respond with text only. Answer the user directly, without tools, markup or translation. "
                      + system)
        messages = [{"role": "system", "content": system}] + [entry for entry, _ in records]
        if len(json.dumps(messages, ensure_ascii=False).encode()) + len(json.dumps(tools)) > 30000:
            raise invalid("The conversation is too long. Open a new session.", 413)
        clips = [np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768 for _, raw in records if raw]
        check_speech = self.turn[-1][1] is not None

        def produce(stop):
            # The audio queue can briefly retain the host lease after playback was interrupted.
            # Retry admission only, never restart an answer after inference began.
            deadline = time.monotonic() + 2
            started = False
            while not stop.is_set():
                try:
                    with resident.admitted() as engine:
                        if stop.is_set():
                            return
                        started = True
                        yield "running", True
                        if check_speech and not engine.hears(clips[-1]):
                            raise invalid("No speech detected.", 422, "no_speech")
                        yield from engine.conversation(messages, clips, list(tools.values()), interleaved, self.limit, stop)
                        return
                except GenerationError as error:
                    if started or error.code != "compute_busy" or time.monotonic() >= deadline:
                        raise
                    stop.wait(0.05)

        return speech.stream(worker, produce)

    async def generate(self, response, tools):
        import nativ_speech_helper as speech
        import numpy as np
        output = identifier("item")
        # With a tool result as the last message Omni can continue speaking long after the answer.
        # Render the final text with the same model's TTS in this case.
        interleaved = self.voice == "omni" and not tools and self.turn[-1][0]["role"] == "user"
        completed = True
        answer, frames = "", 0
        pace = speech.Pace()

        async def emit(samples):
            nonlocal frames
            frames += len(samples) // 2
            await pace.wait(len(samples) / 48000)
            self.push("response.output_audio.delta", response_id=response, item_id=output,
                      delta=base64.b64encode(samples).decode())

        try:
            self.push("response.created", response={"id": response, "status": "in_progress", "host": self.host})
            async with contextlib.aclosing(self.inference(tools, interleaved)) as stream:
                async for kind, piece in stream:
                    if kind == "running":
                        self.push("response.model_running", response_id=response, model=self.model, host=self.host)
                    elif kind == "text":
                        answer += piece
                        if interleaved:
                            self.push("response.output_text.delta", response_id=response, item_id=output, delta=piece)
                    elif kind == "audio":
                        await emit((np.clip(piece, -1, 1) * 32767).astype("<i2").tobytes())
                    elif kind == "done":
                        completed = piece
            calls = calls_from(answer, tools)
            if calls:
                if len(self.turn) + len(calls) > 24:
                    raise invalid("Too many consecutive function calls.", 409)
                self.turn.append((dict(role="assistant", content="", tool_calls=calls), None))
                for call in calls:
                    fn = call["function"]
                    self.pending[call["id"]] = fn["name"]
                    self.push("response.function_call_arguments.done", response_id=response, call_id=call["id"],
                              name=fn["name"], arguments=json.dumps(fn["arguments"], ensure_ascii=False))
            else:
                if not answer.strip() and not frames:
                    raise invalid("Omni produced no answer.", 502, "empty_response")
                if not interleaved:
                    self.push("response.output_text.delta", response_id=response, item_id=output, delta=answer)
                if not interleaved and answer.strip():
                    if self.voice == "omni":
                        worker, resident = peer_translation.conversation_worker(self.folder)
                        chunks = speech.stream(worker, lambda stop: resident.speak(answer, "nl", "female", 512, speech.SEED, stop))
                        async with contextlib.aclosing(chunks):
                            async for chunk in chunks:
                                await emit((np.clip(chunk, -1, 1) * 32767).astype("<i2").tobytes())
                    else:
                        async with contextlib.aclosing(phonon(self.network, self.voice, answer)) as chunks:
                            async for chunk in chunks:
                                await emit(chunk)
                self.push("response.output_audio.done", response_id=response, item_id=output, samples=frames)
                self.history.append((output, self.turn + [(dict(role="assistant", content=answer), None)]))
                self.history = self.history[-MAX_HISTORY:]
                self.turn = []
            self.push("response.done", response={"id": response, "status": "completed" if completed else "incomplete", "host": self.host,
                                                 "pending_calls": list(self.pending)})
        except asyncio.CancelledError:
            raise
        except Exception as error:
            self.turn, self.pending = [], {}
            if self.closed:
                return
            code = error.code if isinstance(error, GenerationError) else "inference_failed"
            self.push("error", response_id=response, error={"code": code, "message": "Voice inference failed on this Mac."})
            self.push("response.done", response={"id": response, "status": "failed"})
