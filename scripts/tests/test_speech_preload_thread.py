"""Speech models preloaded at startup must load on the audio worker thread that runs them (mlx-vlm 0.8.3)."""
import ast
import queue
import threading
from pathlib import Path
from types import SimpleNamespace
import unittest


class FakeAudioQueue:
    """What the fix uses of mlx-vlm's AudioRequestQueue: one worker thread, "done" after every request."""

    def __init__(self, audio):
        self.requests = queue.Queue()
        self.thread = threading.Thread(target=self.run, args=(audio,), daemon=True)
        self.thread.start()

    def is_worker_thread(self):
        return threading.current_thread() is self.thread

    def submit(self, *, kind, model_name, payload):
        request = SimpleNamespace(kind=kind, model_name=model_name, payload=payload, result_queue=queue.Queue())
        self.requests.put(request)
        return SimpleNamespace(result_queue=request.result_queue)

    def run(self, audio):
        while True:
            request = self.requests.get()
            try:
                (audio._run_tts_request if request.kind == "tts" else audio._run_stt_request)(request)
            except Exception as error:
                request.result_queue.put(SimpleNamespace(kind="error", error=error))
            request.result_queue.put(SimpleNamespace(kind="done"))


class SpeechPreloadThreadTests(unittest.TestCase):
    def setUp(self):
        source = Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay/nativ_server.py"
        node = next(node for node in ast.parse(source.read_text()).body
                    if isinstance(node, ast.FunctionDef) and node.name == "install_speech_preload_on_audio_thread")
        namespace = {}
        exec(compile(ast.Module(body=[node], type_ignores=[]), str(source), "exec"), namespace)
        self.install = namespace["install_speech_preload_on_audio_thread"]

        self.loads, self.requests = [], []

        def load(name, *args, model_kind="auto", **kwargs):
            if name == "broken":
                raise RuntimeError("cannot load " + name)
            self.loads.append((name, model_kind, threading.current_thread()))
            return (name, model_kind)

        def speak(request):
            # A real speech request loads through the app's loader on the worker thread.
            self.requests.append(request.payload)
            self.app.get_cached_model(request.model_name, model_kind="audio_tts")

        self.audio = SimpleNamespace(get_cached_model=load, _run_tts_request=speak, _run_stt_request=speak)
        self.worker = FakeAudioQueue(self.audio)
        self.audio._get_audio_queue = lambda: self.worker
        self.app = SimpleNamespace(get_cached_model=load)
        self.install(self.app, self.audio)

    def test_preloaded_speech_models_load_on_the_audio_worker_thread(self):
        self.assertEqual(self.app.get_cached_model("chatterbox", None, model_kind="audio_tts"), ("chatterbox", "audio_tts"))
        self.assertEqual(self.app.get_cached_model("whisper", None, model_kind="audio_stt"), ("whisper", "audio_stt"))
        self.assertEqual(self.loads, [("chatterbox", "audio_tts", self.worker.thread),
                                      ("whisper", "audio_stt", self.worker.thread)])
        self.assertEqual(self.requests, [], "a preload is not a speech request")

    def test_other_models_and_speech_requests_load_where_they_did(self):
        self.app.get_cached_model("qwen", None, model_kind="text_generation")
        self.assertEqual(self.loads, [("qwen", "text_generation", threading.current_thread())])
        speech = SimpleNamespace(input="Goedemiddag")
        done = self.worker.submit(kind="tts", model_name="chatterbox", payload=speech).result_queue.get(timeout=5)
        self.assertEqual(done.kind, "done", "the worker's own load must not wait on itself")
        self.assertEqual(self.requests, [speech])
        self.assertEqual(self.loads[-1], ("chatterbox", "audio_tts", self.worker.thread))

    def test_a_failed_load_reaches_the_preloader(self):
        with self.assertRaisesRegex(RuntimeError, "cannot load broken"):
            self.app.get_cached_model("broken", None, model_kind="audio_tts")

    def test_installing_twice_wraps_once(self):
        wrapped = self.app.get_cached_model
        self.install(self.app, self.audio)
        self.assertIs(self.app.get_cached_model, wrapped)


if __name__ == "__main__":
    unittest.main()
