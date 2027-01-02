"""Private voice operations, paired placement and interruption, without downloading a model."""
import asyncio
import base64
import importlib.util
import io
import json
from pathlib import Path
import sys
import unittest
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch
import uuid
import wave

import httpx

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay"))
import nativ_peers as net
import nativ_routing
from nativ_generation import live_voice as voice
from nativ_generation.live_session import Conversation, calls_from, functions, MAX_AUDIO
from nativ_generation.contracts import GenerationError
sys.path.pop(0)


def wav(samples, rate=24000):
    sink = io.BytesIO()
    with wave.open(sink, "wb") as w:
        w.setparams((1, 2, rate, 0, "NONE", ""))
        w.writeframes(samples)
    return sink.getvalue()


class PlacementTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.air = net.Network(None, "control")
        self.air.me = dict(name="MacBook Pro", id="air")
        self.air.enabled = True
        self.air.target = "prefer:pro"
        self.air.private["pro"] = object()
        self.air.nodes["pro"] = dict(ips=["100.64.10.2"])
        self.owner = str(uuid.uuid4())
        self.headers = {"x-amsi-control": "control", voice.CLIENT: self.owner}
        self.client = httpx.AsyncClient(
            transport=httpx.ASGITransport(app=nativ_routing.Router(None, self.air)),
            base_url="http://127.0.0.1" + voice.PREFIX)
        self.addAsyncCleanup(self.client.aclose)

    async def test_no_access_by_bearer_origin_or_missing_app(self):
        for headers in ({"authorization": "Bearer control", voice.CLIENT: self.owner},
                        {**self.headers, "origin": "http://localhost"}, {"x-amsi-control": "control"}):
            result = await self.client.post("realtime", headers=headers, json={})
            self.assertEqual(result.status_code, 403)

    async def test_offline_fallback_and_hardware_are_distinct(self):
        self.assertEqual(voice.destination(self.air, {}), (None, None))
        result = await self.client.post("realtime", headers=self.headers, json={"allow_local_fallback": False})
        self.assertEqual(result.json()["code"], "fallback_disabled")
        with patch.object(voice, "hardware", return_value=("MacBook Air", "Mac14,2")):
            result = await self.client.post("realtime", headers=self.headers, json={"require_macbook_pro": True})
            self.assertEqual(result.json()["code"], "macbook_pro_required")
            for body in ({"model": "/tmp/test"}, {"allow_local_fallback": 0}, {"voice": "external/test"}):
                result = await self.client.post("realtime", headers=self.headers, json=body)
                self.assertEqual(result.status_code, 400)
        self.air.starting = True
        result = await self.client.post("realtime", headers=self.headers, json={})
        self.assertEqual(result.status_code, 503)

    async def test_active_pair_forwards_to_authenticated_gateway_and_never_switches_midturn(self):
        pro = net.Network(None, "pro-control")
        pro.enabled = True
        pro.nodes["air"] = dict(ips=["100.64.10.1"])
        pro.private["air"] = object()
        pro.connected["air"] = dict(key="paired")
        url = net.url("100.64.10.2")
        self.air.connected["pro"] = dict(url=url, key="paired")
        origin = httpx.AsyncClient

        def peer(**options):
            transport = httpx.ASGITransport(app=pro.gateway, client=("100.64.10.1", 1234))
            return origin(transport=transport, **options)

        async def replies(network, model, text):
            self.assertIs(network, pro)
            self.assertEqual((model, text), (voice.PHONON, "Hallo"))
            yield b"\x00\x01"
            yield b"\x02\x03"

        with patch.object(httpx, "AsyncClient", peer), patch.object(voice, "phonon", replies), \
                patch.object(voice, "hardware", return_value=("MacBook Pro", "Mac15,9")):
            body = {"input": "Hallo", "stream": True, "require_macbook_pro": True, "allow_local_fallback": False}
            result = await self.client.post("speak", headers=self.headers, json=body)
            self.assertEqual(result.status_code, 200)
            self.assertEqual(result.content, bytes(range(4)))
            self.assertEqual(result.headers["x-amsi-route"], "peer")
            self.assertEqual(result.headers["x-amsi-hardware"], "Mac15,9")
            self.assertEqual(result.headers["x-amsi-audio-format"], "pcm_s16le")
            self.assertNotIn("authorization", result.headers)
            self.air.connected["pro"]["key"] = "different"
            result = await self.client.post("speak", headers=self.headers, json=body)
            self.assertEqual(result.status_code, 403)
        owner = self.air, None, self.owner
        with patch.dict(voice._routes, {owner: ("pro", url, "paired")}):
            for _ in range(2):
                result = await self.client.post("events", headers=self.headers, json={"session_id": "id"})
                self.assertEqual(result.json()["code"], "route_changed")
                self.air.connected.clear()
        self.assertEqual((pro.calls, self.air.calls), ({}, {}))

    async def test_isolation_close_and_malformed_requests(self):
        session = Conversation(self.air, {}, {})
        owner = self.air, None, self.owner
        with patch.dict(voice._sessions, {owner: session}):
            close = dict(type="session.close", session_id=session.id)
            foreign = {**self.headers, voice.CLIENT: str(uuid.uuid4())}
            self.assertEqual((await self.client.post("events", headers=foreign, json=close)).status_code, 404)
            self.assertEqual((await self.client.post("events", headers=self.headers, json={})).status_code, 404)
            self.assertFalse(session.closed)
            self.assertEqual((await self.client.post("realtime", headers=self.headers, json={})).status_code, 409)
            self.assertEqual((await self.client.post("events", headers=self.headers, json=close)).status_code, 200)
            self.assertTrue(session.closed)
        self.assertEqual((await self.client.post("events", headers=self.headers, content=b"x"*262145)).status_code, 413)
        with patch.object(voice, "hardware", return_value=("MacBook Pro", "Mac15,9")):
            for settings in (dict(path="/tmp"), dict(model="/tmp"), dict(response_format="mp3"), dict(text="x")):
                body = dict(input="test", stream=True, **settings)
                result = await self.client.post("speak", headers=self.headers, json=body)
                self.assertEqual(result.status_code, 400)

    def test_strip_every_riff_and_validate_pcm(self):
        self.assertEqual(voice.pcm(wav(b"\x01\xff")), b"\x01\xff")
        self.assertEqual(voice.pcm(wav(b"")), b"")
        for chunk in (wav(b"xx", 16000), wav(b"xx")[:-1], b"bad"):
            with self.assertRaises(GenerationError):
                voice.pcm(chunk)


class ConversationTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        # Linux exercises the same queue and tool contracts without importing Metal.
        # The packaged Mac suite uses the actual pacing code and Qwen parser.
        if importlib.util.find_spec("mlx") is None:
            speech = SimpleNamespace(Pace=lambda: SimpleNamespace(wait=AsyncMock()))
            self.enterContext(patch.dict(sys.modules, {"nativ_speech_helper": speech}))
        self.live = Conversation(None, {}, {"route": "peer"})
        self.addAsyncCleanup(self.live.close)

    async def test_cancel_or_speech_drops_queued_deltas_and_keeps_session(self):
        import numpy as np
        emitted = asyncio.Event()

        async def run(*_):
            yield "running", True
            yield "text", "Hello"
            yield "audio", np.array([0.3], dtype=np.float32)
            emitted.set()
            await asyncio.Future()

        self.live.inference = run
        for event in [dict(type="response.cancel"), dict(type="input_audio_buffer.append", audio="AQA=")]:
            emitted.clear()
            await self.live.user("One")
            await self.live.event(dict(type="response.create"))
            await asyncio.wait_for(emitted.wait(), 3)
            with self.assertRaises(GenerationError):
                await self.live.event(dict(type="response.cancel", response_id="stale"))
            await self.live.event(event)
            queue = self.live.queue
            items = [queue.get_nowait() for _ in range(queue.qsize())]
            self.assertEqual([x["type"] for x in items],
                             ["response.created", "output_audio_buffer.cleared", "response.done"])
            self.assertEqual(items[-1]["response"]["status"], "cancelled")
            self.assertFalse(self.live.history)
            self.assertFalse(self.live.turn)
        await self.live.event(dict(type="input_audio_buffer.commit"))
        self.assertEqual(self.live.turn[-1][1], b"\x01\x00")
        self.assertFalse(self.live.audio)

    async def test_audio_and_history_limits(self):
        for chunk in ("", "!", "AA==", base64.b64encode(bytes(MAX_AUDIO + 2)).decode()):
            with self.assertRaises(GenerationError):
                await self.live.event(dict(type="input_audio_buffer.append", audio=chunk))
        self.live.history = [("item", [])]
        self.live.push("response.output_audio.delta", item_id="item")
        await self.live.event(dict(type="conversation.item.truncate", item_id="item"))
        self.assertFalse(self.live.history)
        self.assertEqual(self.live.queue.get_nowait()["type"], "conversation.item.truncated")
        with self.assertRaises(GenerationError):
            await self.live.event(dict(type="response.create"))

    async def test_only_declared_calls_and_once_only_results(self):
        definition = dict(type="function", name="get_weather",
                          parameters=dict(type="object", properties={"city": {"type": "string"}}))
        markup = "<tool_call>\n<function=get_weather>\n<parameter=city>Amsterdam</parameter>\n</function>\n</tool_call>"
        if importlib.util.find_spec("mlx_vlm") is None:
            def parse(block, tools):
                self.assertEqual(block, markup.split("\n", 1)[1].rsplit("\n", 1)[0])
                return {"name": "get_weather", "arguments": {"city": "Amsterdam"}}
            self.enterContext(patch.dict(sys.modules, {
                "mlx_vlm.tools.parsers.qwen3_coder": SimpleNamespace(parse_tool_call=parse),
            }))
        with self.assertRaises(GenerationError):
            functions([definition, definition])
        with self.assertRaises(GenerationError):
            calls_from(markup, {})
        await self.live.event(dict(type="session.update", session={"tools": [definition]}))

        async def run(tools, interleaved):
            self.assertFalse(interleaved)
            yield "running", True
            yield "text", markup
            yield "done", True

        self.live.inference = run
        await self.live.user("Weather?")
        await self.live.event(dict(type="response.create"))
        await self.live.task
        queue = self.live.queue
        items = [queue.get_nowait() for _ in range(queue.qsize())]
        call, = [event for event in items if event["type"] == "response.function_call_arguments.done"]
        self.assertEqual(json.loads(call["arguments"]), {"city": "Amsterdam"})
        self.assertNotIn("response.output_audio.delta", [event["type"] for event in items])
        with self.assertRaises(GenerationError):
            await self.live.event(dict(type="response.create"))
        output = dict(type="conversation.item.create",
                      item=dict(type="function_call_output", call_id=call["call_id"], output="18"))
        await self.live.event(output)
        self.assertEqual(self.live.turn[-1][0]["role"], "tool")
        with self.assertRaises(GenerationError):
            await self.live.event(output)
