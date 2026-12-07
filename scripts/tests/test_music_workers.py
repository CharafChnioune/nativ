from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'PythonDistribution/Overlay'))
try:
    from nativ_music import workers
except ImportError:
    workers = None


class MusicWorkerTests(unittest.TestCase):
    def test_minimax_requires_one_finite_stereo_44100_result(self):
        self.assertIsNotNone(workers, 'Music worker implementation is required')
        from types import SimpleNamespace
        from unittest.mock import patch
        import math
        class Audio:
            def __init__(self, rows): self.rows = rows; self.shape = (len(rows), 2)
        numerical = SimpleNamespace(asarray=lambda a: a.rows,
            isfinite=lambda rows: SimpleNamespace(all=lambda: all(math.isfinite(x) for row in rows for x in row)))
        good = SimpleNamespace(audio=Audio([[0, 0]] * 441), sample_rate=44100)
        with patch.dict(sys.modules, numpy=numerical):
            self.assertEqual(workers.validate_minimax_results([good])[1], 44100)
            for results in ([], [good, good], [SimpleNamespace(audio=Audio([[float('nan'), 0]]), sample_rate=44100)],
                            [SimpleNamespace(audio=Audio([[0, 0]] * 441), sample_rate=32000)]):
                with self.assertRaises(ValueError): workers.validate_minimax_results(results)

    def test_ace_fixed_seed_and_manual_lyrics_disable_rewrite(self):
        self.assertIsNotNone(workers, 'Music worker implementation is required')
        params, config = workers.ace_parameters(dict(prompt='warm', lyrics='  Exact words\n', instrumental=False, seed=42, duration_seconds=30))
        self.assertEqual(params['lyrics'], '  Exact words\n')
        self.assertFalse(params['use_cot_caption']); self.assertFalse(params['use_cot_metas'])
        self.assertFalse(config['use_random_seed']); self.assertEqual(config['seeds'], [42])
        self.assertEqual(config['batch_size'], 1); self.assertEqual(config['audio_format'], 'wav')
        self.assertEqual(params['inference_steps'], 8); self.assertEqual(params['shift'], 1)

    def test_stable_cli_keeps_free_models_and_posttrained_cfg_fixed(self):
        self.assertIsNotNone(workers, 'Music worker implementation is required')
        command = workers.stable_arguments(dict(prompt='Piano', duration_seconds=30, seed=7), Path('/private/candidate.wav'))
        self.assertIn('--free-models', command)
        self.assertEqual(command[command.index('--cfg')+1], '1.0')
        self.assertEqual(command[command.index('--dit')+1], 'sm-music')
        self.assertNotIn('--play', command)
        dit, decoder = workers.STABLE_BUNDLES['stable-audio-3-medium-local']
        command = workers.stable_arguments(dict(prompt='Piano', duration_seconds=300), Path('/private/candidate.wav'), dit, decoder)
        self.assertEqual((command[command.index('--dit')+1], command[command.index('--decoder')+1]), ('medium', 'same-l'))

    def test_acestep_cpp_job_lets_the_language_model_write_missing_lyrics(self):
        self.assertIsNotNone(workers, 'Music worker implementation is required')
        job = workers.acestep_cpp_request(dict(prompt='Nederlandse pop', lyrics='', instrumental=False, duration_seconds=240), 7)
        self.assertEqual((job['lyrics'], job['duration'], job['seed'], job['output_format']), ('', 240.0, 7, 'wav16'))
        self.assertEqual((job['synth_model'], job['lm_model'], job['inference_steps']), ('acestep-v15-xl-turbo-Q8_0.gguf', 'acestep-5Hz-lm-4B-Q8_0.gguf', 8))
        self.assertEqual(workers.acestep_cpp_request(dict(prompt='ambient', instrumental=True, duration_seconds=30), 1)['lyrics'], '[Instrumental]')
        words = '[verse]\nIk loop door de regen\nJij belt me op en ik hoor je stem\n'
        job = workers.acestep_cpp_request(dict(prompt='pop', lyrics=words, instrumental=False, duration_seconds=30), 1)
        self.assertEqual((job['lyrics'], job['vocal_language']), (words, 'nl'))
        english = workers.acestep_cpp_request(dict(prompt='pop', lyrics='I walk in the rain and you call me, my love', instrumental=False, duration_seconds=30), 1)
        self.assertEqual(english['vocal_language'], 'en')
        self.assertEqual(workers.acestep_cpp_request(dict(prompt='Een vrolijk lied over de zee en de zon', lyrics='', instrumental=False, duration_seconds=30), 1)['vocal_language'], 'nl')
        self.assertNotIn('vocal_language', workers.acestep_cpp_request(dict(prompt='K-pop, 120 BPM', lyrics='', instrumental=False, duration_seconds=30), 1))

    def test_worker_handshakes_before_request_without_model_imports(self):
        self.assertIsNotNone(workers, 'Music worker implementation is required')
        import subprocess, os, json
        runtime = 'minimax-music3-mlx-0.6.4'
        environment = dict(os.environ, PYTHONPATH=str(Path(__file__).resolve().parents[2] / 'PythonDistribution/Overlay'))
        process = subprocess.Popen([sys.executable, '-m', 'nativ_music.workers', '--runtime-id', runtime],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=environment)
        try:
            handshake = json.loads(process.stdout.readline())
            self.assertEqual(handshake['runtime_id'], runtime)
            self.assertEqual(handshake['worker'], 'nativ-music')
            with tempfile.TemporaryDirectory() as directory:
                process.stdin.write(json.dumps(dict(protocol=1, type='generate', provider='minimax_mlx',
                    output_dir=directory, request={}, prepared={})) + '\n'); process.stdin.flush()
                remainder, diagnostic = process.communicate(timeout=5)
            self.assertEqual(json.loads(remainder)['type'], 'error')
            self.assertNotIn('Traceback', remainder)  # only safe codes cross the protocol pipe
            self.assertIn('Traceback', diagnostic)  # the cause stays in the private attempt worker.log
        finally:
            if process.poll() is None: process.kill(); process.wait()

    def test_model_receipt_checks_revision_and_file_hash(self):
        self.assertIsNotNone(workers, 'Music worker implementation is required')
        import hashlib, json
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); (root/'weight').write_bytes(b'fixture')
            receipt = dict(profile='fixture', revision='a'*40, files={'weight': hashlib.sha256(b'fixture').hexdigest()})
            (root/'nativ-model.json').write_text(json.dumps(receipt))
            workers.verify_receipt(root, 'fixture', 'a'*40)
            (root/'weight').write_bytes(b'changed')
            with self.assertRaises(ValueError): workers.verify_receipt(root, 'fixture', 'a'*40)


if __name__ == '__main__': unittest.main()
