"""The speech helper's protocol with a stand-in for the model: what Live Translate's client relies on.

The tests need the packaged runtime (mlx, starlette, httpx) and are skipped under another Python:

    <runtime>/python/bin/python3 -I -B -m unittest discover -s scripts/tests -p test_speech_helper.py
"""
import asyncio
import base64
import json
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch
import wave
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay"))
try:
    import mlx.core as mx
    import numpy as np
    from starlette.testclient import TestClient
    from starlette.websockets import WebSocketDisconnect

    import nativ_speech_helper as helper

    AVAILABLE = True
except ImportError:
    AVAILABLE = False

KEY = "test-key"
SPEECH = {"input": "Hallo", "lang": "nl", "voice": "male", "stream": True, "response_format": "pcm",
          "n_predict": 512, "seed": 42}


class FakeEngine:
    """Answers as the model does: pieces of text, speech samples, then whether the answer was whole."""

    def __init__(self):
        self.calls, self.speech = [], True

    def hears(self, clip):
        return self.speech

    def respond(self, instructions, clip, speak, limit, stop):
        self.calls.append(("respond", instructions, len(clip), speak, limit))
        if instructions == "fail":
            raise RuntimeError("private detail")
        if instructions == "long":  # two seconds of speech at once, as the model makes them
            yield from (("audio", np.zeros(6000, np.float32)) for _ in range(8))
        yield "text", "Good "
        if speak:
            yield "audio", np.full(4800, 0.5, np.float32)
        yield "text", "morning."
        yield "done", limit > 1

    def speak(self, text, language, voice, limit, seed, stop):
        self.calls.append(("speak", text, language, voice, limit, seed))
        if text == "long":
            yield from (np.zeros(6000, np.float32) for _ in range(5))
        yield np.full(2400, 0.25, np.float32)
        yield np.full(1200, -0.25, np.float32)


class FakeCodec:
    """Looks back only, as the real codec does: a frame becomes HOP samples holding the frame's number,
    and the newest frame of a decode ends differently for as long as no later frame follows it."""

    HOP, UNFINISHED = 4, -0.5

    def __init__(self):
        self.decoded = []

    def decode(self, codes):
        frames = np.asarray(codes)[0]
        self.decoded.append(len(frames))
        audio = np.repeat(frames.astype(np.float32) / 100, self.HOP)
        audio[-1] = self.UNFINISHED
        return mx.array(audio)


@unittest.skipUnless(AVAILABLE, "Requires the packaged MLX runtime")
class SpeechHelperProtocolTests(unittest.TestCase):
    def setUp(self):
        self.engine = FakeEngine()
        self.worker = ThreadPoolExecutor(max_workers=1)
        self.client = TestClient(helper.create_app(self.engine, self.worker, KEY))
        self.headers = {"Authorization": "Bearer " + KEY}

    def tearDown(self):
        self.client.close()
        self.worker.shutdown()

    def test_idle_translation_weights_reload_only_for_real_speech(self):
        from nativ_generation.memory import GIB, IDLE_TIMEOUT_SECONDS, MemoryBudget
        now = [0]
        system = dict(physical_memory_bytes=64*GIB, available_bytes=48*GIB, device_limit_bytes=48*GIB,
                      system_free_percent=60, system_swap_bytes=0, pressure="normal")
        with tempfile.TemporaryDirectory() as root:
            budget = MemoryBudget(root, read=lambda: dict(system))
            created = []
            def factory(folder):
                created.append(folder)
                return FakeEngine()
            holder = helper.SpeechResident(root,budget=budget,factory=factory,clock=lambda:now[0])
            with patch.object(helper,"checkpoint_estimate",return_value=dict(estimated_bytes=1024,weights_bytes=512)), \
                    patch.object(helper.mx,"get_active_memory",return_value=0),patch.object(helper.mx,"synchronize"), \
                    patch.object(helper.mx,"clear_cache"):
                self.assertEqual(created,[])
                self.assertTrue(holder.hears(np.zeros(50)))
                self.assertEqual(budget.status()["reserved_bytes"],2048)
                now[0] = IDLE_TIMEOUT_SECONDS-1
                holder.unload_if_idle()
                self.assertIsNotNone(holder.engine)
                now[0] += 1
                holder.unload_if_idle()
                self.assertIsNone(holder.engine)
                self.assertEqual(budget.status()["reservations"],[])
                self.assertTrue(holder.hears(np.zeros(50)))
                self.assertEqual(len(created),2)
                now[0] += IDLE_TIMEOUT_SECONDS
                holder.unload_if_idle()

    def connect(self, headers=None):
        return self.client.websocket_connect("/v1/realtime", headers=self.headers if headers is None else headers)

    @staticmethod
    def audio(seconds=0.5):
        return base64.b64encode(np.zeros(int(helper.INPUT_RATE * seconds), "<i2").tobytes()).decode()

    def turn(self, socket, **session):
        """One utterance as the app sends it; returns every event of the answer."""
        socket.send_json({"type": "session.update", "session": {
            "type": "realtime", "instructions": "Translate.", "output_modalities": ["text"], "tools": [],
            "tool_choice": "none", "max_output_tokens": 512, **session}})
        self.assertEqual(socket.receive_json()["type"], "session.updated")
        socket.send_json({"type": "input_audio_buffer.append", "audio": self.audio()})
        socket.send_json({"type": "input_audio_buffer.commit"})
        self.assertEqual(socket.receive_json(), {"type": "input_audio_buffer.committed"})
        socket.send_json({"type": "response.create"})
        events, self.arrivals = [], []
        while not events or events[-1]["type"] not in ("response.done", "error"):
            events.append(socket.receive_json())
            self.arrivals.append(time.monotonic())
        return events

    def test_only_the_app_with_the_key_is_served(self):
        browser = {**self.headers, "Origin": "http://localhost:3000"}
        for headers in ({}, {"Authorization": "Bearer other"}, {"Authorization": KEY}, browser):
            self.assertEqual(self.client.get("/health", headers=headers).status_code, 401, headers)
            self.assertEqual(self.client.post("/tts", json=SPEECH, headers=headers).status_code, 401, headers)
            with self.assertRaises(WebSocketDisconnect) as refused:
                with self.connect(headers):
                    pass
            self.assertEqual(refused.exception.code, 1008, headers)
        answer = self.client.get("/health", headers=self.headers)
        self.assertEqual((answer.status_code, answer.json()), (200, {"status": "ok"}))
        self.assertEqual(self.engine.calls, [])

    def test_speech_is_float32_pcm_at_24_khz(self):
        answer = self.client.post("/tts", json=SPEECH, headers=self.headers)
        self.assertEqual(answer.status_code, 200)
        self.assertEqual(answer.headers["content-type"], "audio/pcm;rate=24000;encoding=float;bits=32")
        samples = np.frombuffer(answer.content, "<f4")
        self.assertEqual((len(samples), samples[0], samples[-1]), (3600, 0.25, -0.25))
        self.assertEqual(self.engine.calls, [("speak", "Hallo", "nl", "male", 512, 42)])
        # The app's warm-up names no voice and no seed.
        warm = {"input": "OK.", "lang": "en", "response_format": "pcm", "n_predict": 8}
        self.assertEqual(self.client.post("/tts", json=warm, headers=self.headers).status_code, 200)
        self.assertEqual(self.engine.calls[-1], ("speak", "OK.", "en", "female", 8, helper.SEED))

    def test_an_invalid_speech_request_never_reaches_the_model(self):
        invalid = [
            {**SPEECH, "input": ""}, {**SPEECH, "input": "   "}, {**SPEECH, "input": 5},
            {**SPEECH, "input": "a" * 32769}, {**SPEECH, "lang": "xx"}, {**SPEECH, "lang": 5},
            {**SPEECH, "voice": "robot"}, {**SPEECH, "n_predict": 0}, {**SPEECH, "n_predict": helper.MAX_SLOTS + 1},
            {**SPEECH, "n_predict": True}, {**SPEECH, "seed": -1}, {**SPEECH, "seed": 2**32},
            {**SPEECH, "response_format": "wav"}, {name: SPEECH[name] for name in SPEECH if name != "input"},
            ["not", "an", "object"],
        ]
        for body in invalid:
            answer = self.client.post("/tts", json=body, headers=self.headers)
            self.assertEqual((answer.status_code, answer.json()), (400, {"error": "invalid speech request"}), body)
        self.assertEqual(self.client.post("/tts", content=b"not json", headers=self.headers).status_code, 400)
        self.assertEqual(self.engine.calls, [])

    def test_an_utterance_is_answered_in_the_order_the_app_reads(self):
        with self.connect() as socket:
            created = socket.receive_json()
            self.assertEqual(created["type"], "session.created")
            self.assertEqual(created["session"]["audio"]["input"]["format"], {"type": "audio/pcm", "rate": 16000})
            self.assertEqual(created["session"]["audio"]["output"]["format"], {"type": "audio/pcm", "rate": 24000})
            events = self.turn(socket)
        self.assertEqual([event["type"] for event in events], [
            "response.created", "response.output_text.delta", "response.output_text.delta",
            "response.output_text.done", "response.done"])
        response = events[0]["response"]["id"]
        self.assertEqual([event["response_id"] for event in events[1:4]], [response] * 3)
        self.assertEqual(events[3]["text"], "".join(event["delta"] for event in events[1:3]))
        self.assertEqual(events[3]["text"], "Good morning.")
        self.assertEqual(events[4]["response"], {"id": response, "status": "completed"})
        self.assertEqual(self.engine.calls, [("respond", "Translate.", 8000, False, 512)])

    def test_speech_arrives_as_16_bit_pcm_between_the_text(self):
        with self.connect() as socket:
            socket.receive_json()
            events = self.turn(socket, output_modalities=["text", "audio"])
        self.assertEqual([event["type"] for event in events][1:4], [
            "response.output_text.delta", "response.output_audio.delta", "response.output_text.delta"])
        samples = np.frombuffer(base64.b64decode(events[2]["delta"]), "<i2")
        self.assertEqual((len(samples), int(samples[0]), int(samples[-1])), (4800, 16383, 16383))
        self.assertEqual(events[2]["response_id"], events[0]["response"]["id"])
        self.assertEqual(events[-1]["response"]["status"], "completed")
        self.assertTrue(self.engine.calls[0][3])

    def test_speech_is_sent_at_the_tempo_it_is_heard(self):
        """The app keeps at most two seconds of speech in transit, so the helper stays half a second ahead."""
        with self.connect() as socket:
            socket.receive_json()
            events = self.turn(socket, instructions="long", output_modalities=["text", "audio"])
        heard = [at for event, at in zip(events, self.arrivals) if event["type"] == "response.output_audio.delta"]
        self.assertEqual(len(heard), 9)
        # Pieces of a quarter second: three are within the lead, the eighth is due 1.25 seconds after the first.
        self.assertLess(heard[2] - heard[0], 0.2)
        self.assertGreater(heard[7] - heard[0], 1.2)
        self.assertLess(heard[7] - heard[0], 1.75)
        self.assertEqual(events[-1]["response"]["status"], "completed")
        started = time.monotonic()
        answer = self.client.post("/tts", json={**SPEECH, "input": "long"}, headers=self.headers)
        self.assertEqual((answer.status_code, len(answer.content)), (200, (5 * 6000 + 3600) * 4))
        self.assertGreater(time.monotonic() - started, 0.7)

    def test_an_answer_cut_off_by_the_limit_is_reported_incomplete(self):
        with self.connect() as socket:
            socket.receive_json()
            events = self.turn(socket, max_output_tokens=1)
        self.assertEqual(events[-1]["response"]["status"], "incomplete")

    def test_an_utterance_without_speech_never_reaches_the_model(self):
        self.engine.speech = False
        with self.connect() as socket:
            socket.receive_json()
            events = self.turn(socket, output_modalities=["text", "audio"])
        self.assertEqual([event["type"] for event in events], ["response.created", "response.done"])
        self.assertEqual(events[-1]["response"], {
            "id": events[0]["response"]["id"], "status": "completed",
            "status_details": {"type": "completed", "reason": "no_speech"}})
        self.assertEqual(self.engine.calls, [])

    def test_a_wrong_event_gets_an_error_and_the_socket_stays_usable(self):
        def refused(socket, event, kind="invalid_request_error"):
            socket.send_text(event if isinstance(event, str) else json.dumps(event))
            answer = socket.receive_json()
            self.assertEqual((answer["type"], answer["error"]["type"]), ("error", kind), event)

        with self.connect() as socket:
            socket.receive_json()
            for event in ("not json", [1], {"no": "type"}, {"type": "conversation.item.create"},
                          {"type": "response.create"}, {"type": "input_audio_buffer.commit"},
                          {"type": "input_audio_buffer.append", "audio": "@@@"},
                          {"type": "input_audio_buffer.append", "audio": base64.b64encode(b"odd").decode()}):
                refused(socket, event)
            for session in ({"tools": [{"type": "function", "name": "x"}]}, {"tool_choice": "auto"},
                            {"output_modalities": ["audio"]}, {"max_output_tokens": helper.MAX_SLOTS + 1},
                            {"instructions": 5}):
                refused(socket, {"type": "session.update", "session": session})
            self.assertEqual(self.engine.calls, [])
            # A failure in the model ends that answer only, and says nothing about what went wrong.
            events = self.turn(socket, instructions="fail")
            self.assertEqual([event["type"] for event in events], ["response.created", "error"])
            self.assertEqual(events[-1]["error"]["type"], "server_error")
            self.assertNotIn("private detail", json.dumps(events))
            self.assertEqual(self.turn(socket)[-1]["response"]["status"], "completed")
            # Once audio has arrived, the session can no longer change under it.
            socket.send_json({"type": "input_audio_buffer.append", "audio": self.audio()})
            refused(socket, {"type": "session.update", "session": {"instructions": "Other."}})

    def test_more_audio_than_an_utterance_holds_is_refused(self):
        with self.connect() as socket:
            socket.receive_json()
            for _ in range(helper.MAX_INPUT_BYTES // (2 * 2 * helper.INPUT_RATE)):
                socket.send_json({"type": "input_audio_buffer.append", "audio": self.audio(2)})
            socket.send_json({"type": "input_audio_buffer.append", "audio": self.audio(2)})
            self.assertEqual(socket.receive_json()["type"], "error")
            # What was accepted before is still answered.
            socket.send_json({"type": "input_audio_buffer.commit"})
            self.assertEqual(socket.receive_json(), {"type": "input_audio_buffer.committed"})

    def test_closing_a_stream_stops_the_model(self):
        stopped = threading.Event()

        def produce(stop):
            yield 1
            if stop.wait(5):
                stopped.set()

        async def take_one():
            items = helper.stream(self.worker, produce)
            async for _ in items:
                break
            await items.aclose()

        asyncio.run(take_one())
        self.assertTrue(stopped.wait(5))


@unittest.skipUnless(AVAILABLE and shutil.which("say"), "Requires the packaged MLX runtime and macOS speech")
class SpeechCheckTests(unittest.TestCase):
    """The bundled Silero model, as the helper loads it: a short quiet word passes, room sounds do not."""

    def test_a_quiet_word_is_speech_and_noise_clicks_or_a_blip_of_voice_are_not(self):
        from mlx_audio.vad import load

        engine = SimpleNamespace(vad=load(helper.VAD))
        hears = lambda clip: helper.Engine.hears(engine, clip.astype(np.float32))  # noqa: E731
        rng = np.random.default_rng(1)
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "word.wav"
            subprocess.run(["say", "-o", str(path), "--data-format=LEI16@16000", "ja"], check=True)
            with wave.open(str(path)) as file:
                word = np.frombuffer(file.readframes(file.getnframes()), "<i2") / 32768
        word *= 0.01 / np.sqrt(np.mean(word ** 2))  # -40 dBFS
        noise = rng.standard_normal(2 * helper.INPUT_RATE) * 0.02  # -34 dBFS
        clicks = np.zeros(2 * helper.INPUT_RATE)
        clicks[::4000] = 0.5  # a key every quarter second
        self.assertTrue(hears(np.concatenate([np.zeros(3200), word, np.zeros(6400)])))
        # 64 ms from the loudest part of the word: one window at 0.5 called this speech, Silero's 250 ms rule does not.
        centre = int(np.argmax(np.convolve(word ** 2, np.ones(320), "same")))
        blip = word[centre - 512:centre + 512] * np.hanning(1024)
        self.assertFalse(hears(np.concatenate([np.zeros(3200), blip, np.zeros(6400)])))
        self.assertFalse(hears(np.zeros(helper.INPUT_RATE)))
        self.assertFalse(hears(noise))
        self.assertFalse(hears(clicks))
        self.assertFalse(hears(np.zeros(0)))


@unittest.skipUnless(AVAILABLE, "Requires the packaged MLX runtime")
class SpeechDecoderTests(unittest.TestCase):
    def stream(self, count):
        codec = FakeCodec()
        decoder = helper.SpeechDecoder(codec)
        return codec, decoder, [decoder.push(mx.full((12,), number)) for number in range(1, count + 1)]

    def test_streamed_samples_are_those_of_one_decode(self):
        for count in (1, 5, helper.SpeechDecoder.MINIMUM, 30):
            codec, decoder, parts = self.stream(count)
            parts.append(decoder.finish())
            streamed = np.concatenate([part for part in parts if part is not None])
            expected = np.repeat(np.arange(1, count + 1, dtype=np.float32) / 100, FakeCodec.HOP)
            if count >= helper.SpeechDecoder.MINIMUM:
                expected[-1] = FakeCodec.UNFINISHED  # one decode of the whole sentence ends like this too
            np.testing.assert_array_equal(streamed, expected, str(count))
            self.assertIsNone(decoder.finish(), "nothing is sent twice")
            self.assertGreaterEqual(min(codec.decoded), helper.SpeechDecoder.MINIMUM, "short decodes round differently")

    def test_the_newest_frame_waits_for_a_later_one(self):
        step = helper.SpeechDecoder.STEP
        codec, decoder, parts = self.stream(3 * step + 1)
        sent = [None if part is None else len(part) // FakeCodec.HOP for part in parts]
        self.assertEqual(sent, [step if number > step and (number - 1) % step == 0 else None
                                for number in range(1, 3 * step + 2)])
        self.assertEqual(len(decoder.finish()) // FakeCodec.HOP, 1)
        self.assertIsNone(helper.SpeechDecoder(codec).finish(), "an answer without speech has nothing to decode")


if __name__ == "__main__":
    unittest.main()
