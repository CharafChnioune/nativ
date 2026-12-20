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
    def test_a_music_model_must_return_one_finite_stereo_44100_result(self):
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
            self.assertEqual(workers.validate_results([good])[1], 44100)
            for results in ([], [good, good], [SimpleNamespace(audio=Audio([[float('nan'), 0]]), sample_rate=44100)],
                            [SimpleNamespace(audio=Audio([[0, 0]] * 441), sample_rate=32000)]):
                with self.assertRaises(ValueError): workers.validate_results(results)

    def test_ace_fixed_seed_and_manual_lyrics_disable_rewrite(self):
        self.assertIsNotNone(workers, 'Music worker implementation is required')
        params, config = workers.ace_parameters(dict(prompt='warm', lyrics='  Exact words\n', instrumental=False, seed=42, duration_seconds=30))
        self.assertEqual(params['lyrics'], '  Exact words\n')
        self.assertFalse(params['use_cot_caption']); self.assertFalse(params['use_cot_metas'])
        self.assertFalse(config['use_random_seed']); self.assertEqual(config['seeds'], [42])
        self.assertEqual(config['batch_size'], 1); self.assertEqual(config['audio_format'], 'wav')
        self.assertEqual(params['inference_steps'], 8); self.assertEqual(params['shift'], 1)

    def test_stable_audio_runs_the_fixed_posttrained_profile_on_mlx_audio(self):
        self.assertIsNotNone(workers, 'Music worker implementation is required')
        from types import ModuleType
        from unittest.mock import patch
        calls = []
        class Model:
            def generate(self, **arguments): calls.append(arguments); return iter(['result'])
        utils = ModuleType('mlx_audio.music.utils'); utils.load_model = lambda path: calls.append(path) or Model()
        audio_io = ModuleType('mlx_audio.audio_io'); audio_io.write = lambda *arguments: calls.append(arguments)
        library = {'mlx_audio': ModuleType('mlx_audio'), 'mlx_audio.music': ModuleType('mlx_audio.music'),
                   'mlx_audio.music.utils': utils, 'mlx_audio.audio_io': audio_io}
        request = dict(prompt='Piano', duration_seconds=300, seed=7)
        prepared = dict(model_path='/models/medium', profile_id='stable-audio-3-medium-local')
        output, emit = Path('/private/candidate.wav'), lambda *arguments, **details: None
        receipt = lambda path, profile, revision: calls.append((profile, revision)) or Path(path)
        with patch.dict(sys.modules, library), patch.object(workers, 'verify_receipt', side_effect=receipt), \
             patch.object(workers, 'validate_results', return_value=('audio', 44100)):
            with patch.object(workers.importlib.metadata, 'version', return_value='0.6.10'):
                effective = workers.run_stable(request, prepared, output, emit)
                with self.assertRaises(ValueError): workers.run_stable(request, dict(prepared, profile_id='other'), output, emit)
            self.assertEqual(calls, [('stable-audio-3-medium-local', workers.STABLE_MODELS['stable-audio-3-medium-local']), '/models/medium',
                                     dict(text='Piano', duration=300, steps=8, seed=7, cfg_scale=1.0), (output, 'audio', 44100)])
            self.assertEqual(effective, dict(seed=7, steps=8, cfg_scale=1.0, sample_rate=44100, channels=2))
            # Another library version than the measured one is refused before any model is read.
            with patch.object(workers.importlib.metadata, 'version', return_value='0.6.4'), self.assertRaises(ValueError):
                workers.run_stable(request, prepared, output, emit)
            self.assertEqual(len(calls), 4)

    def test_ace_music_runs_the_pinned_checkpoint_through_mlx_audio_and_checks_the_file(self):
        self.assertIsNotNone(workers, 'Music worker implementation is required')
        from types import ModuleType
        from unittest.mock import patch
        import wave
        calls = []
        def song(caption, lyrics, model, **options):
            calls.append((caption, lyrics, model, {key: value for key, value in options.items() if key != 'output_path'}))
            with wave.open(str(options['output_path']), 'wb') as audio:
                audio.setnchannels(2); audio.setsampwidth(2); audio.setframerate(rate); audio.writeframes(b'\0' * 400)
        utils = ModuleType('mlx_audio.music.utils'); utils.load_model = lambda path: calls.append(path) or 'model'
        generate = ModuleType('mlx_audio.music.generate'); generate.generate_music = song
        library = {'mlx_audio': ModuleType('mlx_audio'), 'mlx_audio.music': ModuleType('mlx_audio.music'),
                   'mlx_audio.music.utils': utils, 'mlx_audio.music.generate': generate}
        request = dict(prompt='Nederlandse rap', lyrics='[verse]\nwoorden', duration_seconds=180, seed=7)
        prepared, emit = dict(model_path='/models/flash', profile_id='ace-music-v1-flash-local'), lambda *arguments, **details: None
        receipt = lambda path, profile, revision: calls.append((profile, revision)) or Path(path)
        with tempfile.TemporaryDirectory() as folder, patch.dict(sys.modules, library), patch.object(workers, 'verify_receipt', side_effect=receipt):
            output = Path(folder) / 'candidate.wav'
            with patch.object(workers.importlib.metadata, 'version', return_value='0.6.12'):
                rate = 48000
                effective = workers.run_ace_music(request, prepared, output, emit)
                self.assertEqual(calls, [('ace-music-v1-flash-local', workers.ACE_MUSIC['revision']), '/models/flash',
                                         ('Nederlandse rap', '[verse]\nwoorden', 'model', dict(duration=180, steps=15, seed=7, verbose=False))])
                self.assertEqual(effective, dict(seed=7, steps=15, duration_semantics='ceiling', sample_rate=48000, channels=2))
                rate = 44100
                with self.assertRaises(ValueError): workers.run_ace_music(request, prepared, output, emit)
            # Another library version than the pinned one is refused before any model is read.
            with patch.object(workers.importlib.metadata, 'version', return_value='0.6.10'), self.assertRaises(ValueError):
                workers.run_ace_music(request, prepared, output, emit)
            self.assertEqual(len(calls), 6)

    def test_ace_mlx_decodes_every_frame_once_with_context_around_it(self):
        self.assertIsNotNone(workers, 'Music worker implementation is required')
        for frames in (1, 250, 251, 1000, 4500, 15000):
            windows = workers.decode_windows(frames)
            kept = [(low + skip, low + skip + keep) for low, high, skip, keep in windows]
            self.assertEqual((kept[0][0], kept[-1][1]), (0, frames))
            self.assertTrue(all(left[1] == right[0] for left, right in zip(kept, kept[1:])), 'every frame once, in order')
            for (low, high, skip, keep), (start, stop) in zip(windows, kept):
                self.assertEqual((start - low, high - stop), (min(start, 16), min(frames - stop, 16)))

    def test_ace_mlx_builds_the_xl_encoders_at_their_own_size(self):
        self.assertIsNotNone(workers, 'Music worker implementation is required')
        config = dict(hidden_size=2560, intermediate_size=9728, num_attention_heads=32, num_key_value_heads=8, num_hidden_layers=32,
                      encoder_hidden_size=2048, encoder_intermediate_size=6144, encoder_num_attention_heads=16, encoder_num_key_value_heads=8)
        wide, narrow = workers.ace_mlx_sizes(config)
        self.assertEqual((wide['hidden_size'], wide['intermediate_size'], wide['num_attention_heads']), (2560, 9728, 32))
        self.assertEqual([narrow[key] for key in ('hidden_size', 'intermediate_size', 'num_attention_heads', 'num_key_value_heads', 'num_hidden_layers')],
                         [2048, 6144, 16, 8, 32])

    def test_mlx_manifests_worker_and_catalog_name_the_same_runtime_and_weights(self):
        self.assertIsNotNone(workers, 'Music worker implementation is required')
        import hashlib, json, re
        from nativ_music.catalog import profiles
        folder = Path(__file__).resolve().parents[2] / 'PythonDistribution/MusicRuntimes'
        manifests = {manifest['profile_id']: manifest for manifest in map(json.loads, (path.read_text() for path in folder.glob('*.json')))}
        catalog = {profile['id']: profile for profile in profiles() if profile['deployment'] == 'local'}
        self.assertEqual(set(manifests), set(catalog))
        revisions = {workers.ACE_MLX['profile']: workers.ACE_MLX_MODEL_REVISION, workers.ACE_MUSIC['profile']: workers.ACE_MUSIC['revision'], **workers.STABLE_MODELS}
        for identifier, revision in revisions.items():
            manifest, profile, lock = manifests[identifier], catalog[identifier], folder / manifests[identifier]['lock']['path']
            self.assertEqual({manifest['id'], profile['runtime'], workers.RUNTIMES[manifest['provider']], manifest['worker']['args'][1]}, {manifest['id']})
            self.assertEqual((manifest['provider'], manifest['models']['revision']), (profile['provider'], revision))
            self.assertEqual(hashlib.sha256(lock.read_bytes()).hexdigest(), manifest['lock']['sha256'])
            self.assertEqual(manifest['models']['bytes'], sum(item['bytes'] for item in manifest['models']['files']))
            self.assertEqual(manifest['sampling']['steps'], profile['defaults']['steps'])
            # The model code is the MLX library of Nativ's founder: a release, or a pinned source archive of a branch.
            self.assertNotEqual(bool(re.search(r'^mlx-audio==0\.6\.1[02] ', lock.read_text(), re.M)), '/Neywa-Labs/mlx-audio/' in manifest.get('source', {}).get('url', ''))
        ace = manifests[workers.ACE_MLX['profile']]
        self.assertEqual((ace['sampling']['steps'], ace['sampling']['shift'], catalog[ace['profile_id']]['defaults']['shift']),
                         (workers.ACE_MLX['steps'], workers.ACE_MLX['shift'], workers.ACE_MLX['shift']))

    def test_worker_handshakes_before_request_without_model_imports(self):
        self.assertIsNotNone(workers, 'Music worker implementation is required')
        import subprocess, os, json
        runtime = 'minimax-music3-mlx-0.6.4'
        environment = dict(os.environ, PYTHONPATH=str(Path(__file__).resolve().parents[2] / 'PythonDistribution/Overlay'))
        process = subprocess.Popen([sys.executable, '-B', '-m', 'nativ_music.workers', '--runtime-id', runtime],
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
