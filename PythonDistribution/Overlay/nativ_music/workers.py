"""Owned one-job workers. Heavy imports happen only after the identity handshake.

The supervisor owns process groups, parent-death protection, cancellation and the
compute lease. Every engine is forced offline; installation is a separate action.
"""
from __future__ import annotations
import contextlib
import hashlib
import importlib.metadata
import importlib.util
import json
import math
import os
from pathlib import Path
import re
import resource
import runpy
import secrets
import shutil
import subprocess
import sys
import traceback

ACE_MODEL_REVISION = '19671f406d603126926c1b7e2adc169acbcade22'
MINIMAX_MODEL_REVISION = 'd00a12c3c7f80eb66379dd02dd0f30ed0ce2d96e'
STABLE_MODEL_REVISION = '30cb2644da54bfa63275d1bc7f1fa67fc718680f'
ACE_CPP_MODEL_REVISION = '666ac70204440867d8c01ba4b119cc79c95b370a'
RUNTIMES = {'acestep': 'acestep-1.5-ca1e85f', 'minimax_mlx': 'minimax-music3-mlx-0.6.4',
            'stable_audio_mlx': 'stable-audio-3-mlx-790793b', 'acestep_cpp': 'acestep-cpp-973517b'}
# Stable Audio 3 profiles share one runtime: the profile picks the DiT and its codec.
STABLE_BUNDLES = {'stable-audio-3-small-local': ('sm-music', 'same-s'), 'stable-audio-3-medium-local': ('medium', 'same-l')}
ACE_CPP = dict(profile='acestep-v15-xl-turbo-local', synth_model='acestep-v15-xl-turbo-Q8_0.gguf',
               lm_model='acestep-5Hz-lm-4B-Q8_0.gguf', steps=8, shift=3.0)


def digest(path):
    value = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''): value.update(chunk)
    return value.hexdigest()


def verify_receipt(directory, profile, revision):
    directory = Path(directory).resolve(strict=True)
    receipt = json.loads((directory / 'nativ-model.json').read_text())
    if receipt.get('profile') != profile or receipt.get('revision') != revision or not receipt.get('files'):
        raise ValueError('Model receipt does not match the pinned profile')
    for name, expected in receipt['files'].items():
        path = (directory / name).resolve(strict=True)
        if not path.is_relative_to(directory) or not path.is_file() or digest(path) != expected:
            raise ValueError('Model inventory integrity check failed')
    return directory


def ace_parameters(request):
    seed = request.get('seed', secrets.randbelow(2**31))
    params = dict(caption=request['prompt'], lyrics=request.get('lyrics', ''),
        instrumental=request['instrumental'], duration=request['duration_seconds'],
        seed=seed, inference_steps=8, shift=1.0, task_type='text2music',
        thinking=False, use_cot_metas=False, use_cot_caption=False, use_cot_language=False,
        bpm=request.get('bpm'), keyscale=request.get('key', ''),
        timesignature=str(request.get('time_signature', '')))
    config = dict(batch_size=1, allow_lm_batch=False, use_random_seed=False,
                  seeds=[seed], audio_format='wav')
    return params, config


def validate_minimax_results(results):
    if len(results) != 1: raise ValueError('MiniMax must return one completed result')
    result = results[0]
    audio = result.audio
    if result.sample_rate != 44100 or len(audio.shape) != 2 or audio.shape[1] != 2 or not audio.shape[0]:
        raise ValueError('MiniMax output must be 44.1 kHz stereo')
    # Conversion occurs in the worker only; parent never imports numpy/MLX.
    import numpy as np
    if not np.isfinite(np.asarray(audio)).all(): raise ValueError('MiniMax output contains non-finite samples')
    return audio, result.sample_rate


def stable_arguments(request, output, dit='sm-music', decoder='same-s'):
    args = ['--prompt', request['prompt'], '--dit', dit, '--decoder', decoder,
        '--seconds', str(request['duration_seconds']), '--steps', '8', '--cfg', '1.0',
        '--dit-dtype', 'fp16', '--free-models', '--out', str(output)]
    if 'seed' in request: args += ['--seed', str(request['seed'])]
    return args


def run_minimax(request, prepared, output, emit):
    for package, required in [('mlx-audio', '0.6.4'), ('mlx', '0.32.4'), ('transformers', '5.15.1')]:
        if importlib.metadata.version(package) != required: raise ValueError('MiniMax runtime lock mismatch')
    model_path = verify_receipt(prepared['model_path'], 'minimax-music3-mxfp8-local', MINIMAX_MODEL_REVISION)
    import mlx_audio
    package_root = Path(mlx_audio.__file__).parent
    for relative, expected in {'music/models/minimax_music3/minimax_music3.py': '303fc5d11c1c32c66478e6fbf713d32011ac5823993bf4edc5edae18c0acc23c', 'music/utils.py': '8ddb78f59dbaf9b9bbf2fb47d62b8c22d50fec6be1502a4954b2640f2b7dd48e'}.items():
        if digest(package_root / relative) != expected: raise ValueError('MiniMax music implementation source mismatch')
    from mlx_audio.music.utils import load_model
    from mlx_audio.audio_io import write
    emit('stage', stage='preparing')
    model = load_model(str(model_path))
    seed = request.get('seed', secrets.randbelow(2**31))
    emit('dispatch'); emit('stage', stage='generating')
    results = list(model.generate(text=request['prompt'], lyrics=request['lyrics'],
        duration=request['duration_seconds'], steps=30, seed=seed))
    audio, rate = validate_minimax_results(results)
    emit('stage', stage='writing_audio')
    write(output, audio, rate)
    return dict(seed=seed, steps=30, duration_semantics='ceiling', sample_rate=rate, channels=2)


def run_ace(request, prepared, output, emit):
    if sys.version_info[:2] != (3, 12): raise ValueError('ACE-Step requires the isolated Python 3.12 runtime')
    checkpoint = verify_receipt(prepared['checkpoints_dir'], 'acestep-v15-turbo-local', ACE_MODEL_REVISION)
    os.environ['ACESTEP_CHECKPOINTS_DIR'] = str(checkpoint)
    os.environ['ACESTEP_DISABLE_TQDM'] = '1'
    for component in ('acestep-v15-turbo', 'vae', 'Qwen3-Embedding-0.6B'):
        if not (checkpoint / component).is_dir(): raise ValueError('ACE-Step checkpoint is incomplete')
    from acestep.handler import AceStepHandler
    from acestep.inference import GenerationParams, GenerationConfig, generate_music
    from acestep.llm_inference import LLMHandler
    emit('stage', stage='preparing')
    # Upstream's generic preflight insists on its bundled 1.7B LM even when
    # thinking=False. This wrapper validates exactly the accepted components.
    private = output.parent / 'ace-checkpoints'
    private.mkdir()
    for component in ('acestep-v15-turbo', 'vae', 'Qwen3-Embedding-0.6B'):
        destination = private / component
        destination.mkdir()
        for source_file in (checkpoint / component).iterdir():
            if source_file.is_file(): (destination / source_file.name).symlink_to(source_file)
    import acestep
    for source_file in (Path(acestep.__file__).parent / 'models/turbo').glob('*.py'):
        target = private / 'acestep-v15-turbo' / source_file.name
        if target.is_symlink() or target.exists(): target.unlink()
        shutil.copyfile(source_file, target)
    os.environ['ACESTEP_CHECKPOINTS_DIR'] = str(private)
    handler = AceStepHandler()
    handler._ensure_models_present = lambda **kwargs: None
    handler._sync_model_code_if_needed = lambda *args: None
    _, success = handler.initialize_service(project_root=str(private.parent),
        config_path='acestep-v15-turbo', device='mps', use_flash_attention=False,
        compile_model=False, offload_to_cpu=True, use_mlx_dit=True)
    if not success: raise ValueError('ACE-Step model preparation failed')
    params, config = ace_parameters(request)
    emit('dispatch'); emit('stage', stage='generating')
    result = generate_music(handler, LLMHandler(), GenerationParams(**params),
        GenerationConfig(**config), save_dir=str(output.parent))
    if not result.success or len(result.audios) != 1: raise ValueError('ACE-Step did not return one completed result')
    path = Path(result.audios[0]['path']).resolve(strict=True)
    if not path.is_relative_to(output.parent.resolve()) or path.suffix.lower() != '.wav': raise ValueError('ACE-Step output escaped the private job directory')
    if path != output: shutil.copyfile(path, output)
    return dict(seed=params['seed'], steps=8, shift=1.0, thinking=False, sample_rate=48000, channels=2)


def run_stable(request, prepared, output, emit):
    profile = prepared.get('profile_id') or 'stable-audio-3-small-local'
    if profile not in STABLE_BUNDLES: raise ValueError('Unknown Stable Audio profile')
    dit, decoder = STABLE_BUNDLES[profile]
    source = Path(prepared['source_path']).resolve(strict=True)
    model_root = verify_receipt(prepared['model_path'], profile, STABLE_MODEL_REVISION)
    script = source / 'optimized/mlx/scripts/sa3_mlx.py'
    if not script.is_file(): raise ValueError('Pinned Stable Audio MLX source is missing')
    sys.path.insert(0, str(script.parent))
    # Replace upstream's mutable auto-downloader before importing the pipeline.
    import weights
    def local_only(name, verbose=True):
        relative = weights.FLAT_MANIFEST.get(name)
        if not relative: raise ValueError('Unexpected Stable Audio model component')
        path = model_root / relative
        if not path.is_file(): raise ValueError('Prepared Stable Audio component is missing')
        return path
    weights.ensure_local = local_only
    weights.is_present = lambda name: name in weights.FLAT_MANIFEST and (model_root / weights.FLAT_MANIFEST[name]).is_file()
    # Upstream preflight includes the editing-only encoder: omit it for text-to-music.
    weights.DIT_BUNDLES[dit] = [x for x in weights.DIT_BUNDLES[dit] if 'encoder' not in x[0]]
    sys.argv = [str(script)] + stable_arguments(request, output, dit, decoder)
    emit('dispatch'); emit('stage', stage='generating')
    runpy.run_path(str(script), run_name='__main__')
    return dict(steps=8, cfg_scale=1.0, free_models=True, sample_rate=44100, channels=2,
                **({'seed': request['seed']} if 'seed' in request else {}))


DUTCH_WORDS = frozenset('de het een ik jij mij mijn niet en van dat die op met voor zijn naar maar ook als wat nog wel geen wij ze zij er om door bij uit aan over nooit altijd hier waar hoe jou'.split())
ENGLISH_WORDS = frozenset('the a i you me my not and of that on with for your to it they but so all be are was this when what never always here where how love'.split())


def singing_language(text):
    """'nl' or 'en' when the words clearly say so, else '' and ACE-Step's language model decides.

    shortcut: Dutch and English only; left to itself the model sang Dutch lyrics as Norwegian."""
    words = re.findall(r"[a-zà-ÿ']+", text.lower())
    dutch, english = sum(w in DUTCH_WORDS for w in words), sum(w in ENGLISH_WORDS for w in words)
    return 'nl' if dutch >= 3 and dutch > 2 * english else 'en' if english >= 3 and english > 2 * dutch else ''


def acestep_cpp_request(request, seed):
    """The acestep.cpp job. Empty lyrics let its language model write them, in the language of the prompt."""
    lyrics = '[Instrumental]' if request['instrumental'] else request.get('lyrics', '')
    job = dict(caption=request['prompt'], lyrics=lyrics, duration=float(request['duration_seconds']), seed=seed,
               inference_steps=ACE_CPP['steps'], shift=ACE_CPP['shift'], output_format='wav16',
               synth_model=ACE_CPP['synth_model'], lm_model=ACE_CPP['lm_model'])
    if not request['instrumental']:
        language = singing_language(lyrics if lyrics.strip() else request['prompt'])
        if language: job['vocal_language'] = language
    return job


def run_acestep_cpp(request, prepared, output, emit):
    model_root = verify_receipt(prepared['model_path'], ACE_CPP['profile'], ACE_CPP_MODEL_REVISION)
    tools = Path(prepared['source_path']).resolve(strict=True).parent / 'bin'
    for tool in ('ace-lm', 'ace-synth'):
        if not (tools / tool).is_file(): raise ValueError('The built acestep.cpp tools are missing')
    seed = request.get('seed', secrets.randbelow(2**31))
    work = output.parent
    job = work / 'acestep-request.json'
    job.write_text(json.dumps(acestep_cpp_request(request, seed)))
    emit('dispatch'); emit('stage', stage='generating')
    # The tools write request0.json (lyrics, codes) and then request00.wav next to their input.
    # Their own output goes to the private worker log, never to the protocol stream.
    for command in ([str(tools / 'ace-lm'), '--models', str(model_root), '--request', str(job)],
                    [str(tools / 'ace-synth'), '--models', str(model_root), '--request', str(work / 'acestep-request0.json')]):
        subprocess.run(command, cwd=work, stdin=subprocess.DEVNULL, stdout=sys.stderr, stderr=sys.stderr, check=True)
    produced = work / 'acestep-request00.wav'
    if not produced.is_file(): raise ValueError('acestep.cpp returned no audio')
    emit('stage', stage='writing_audio')
    produced.replace(output)
    return dict(seed=seed, steps=ACE_CPP['steps'], shift=ACE_CPP['shift'], duration_semantics='target', sample_rate=48000, channels=2)


def main():
    # Only the supervisor-created stdin is accepted; no listening socket or UI.
    runtime = os.environ.get('NATIV_MUSIC_RUNTIME_ID')
    if '--runtime-id' in sys.argv:
        runtime = sys.argv[sys.argv.index('--runtime-id') + 1]
    if runtime not in RUNTIMES.values(): raise ValueError('A known runtime identity is required')
    stream = sys.stdout
    def emit(kind, **details):
        stream.write(json.dumps(dict(type=kind, **details), allow_nan=False) + '\n'); stream.flush()
    emit('handshake', protocol=1, worker='nativ-music', runtime_id=runtime)
    line = sys.stdin.buffer.readline(128 * 1024 + 1)
    if not line or len(line) > 128 * 1024: raise ValueError('Invalid bounded worker request')
    envelope = json.loads(line)
    provider = envelope['provider']
    if RUNTIMES.get(provider) != runtime: raise ValueError('Runtime/provider identity mismatch')
    if envelope.get('protocol') != 1 or envelope.get('type') != 'generate': raise ValueError('Worker protocol mismatch')
    output_dir = Path(envelope['output_dir']).resolve(strict=True)
    output = output_dir / 'candidate.wav'
    prepared = dict(envelope.get('prepared', {}), profile_id=(envelope.get('profile') or {}).get('id'))
    os.environ.update(HF_HUB_OFFLINE='1', TRANSFORMERS_OFFLINE='1', HF_DATASETS_OFFLINE='1')
    try:
        if provider not in ('acestep', 'acestep_cpp') and importlib.util.find_spec('mlx'):  # bound MLX's buffer cache (see nativ_video.workers)
            importlib.import_module('mlx.core').set_cache_limit(4 << 30)
        with contextlib.redirect_stdout(sys.stderr):
            effective = dict(acestep=run_ace, minimax_mlx=run_minimax, stable_audio_mlx=run_stable,
                             acestep_cpp=run_acestep_cpp)[provider](envelope['request'], prepared, output, emit)
        if not output.is_file(): raise ValueError('Worker returned no audio')
        mx = sys.modules.get('mlx.core')  # measured, never imported just for metrics
        emit('result', path=str(output), effective_parameters=effective,
             metadata={'runtime_id': runtime, 'sample_rate': effective['sample_rate'], 'channels': 2,
                       'mlx_peak_memory_bytes': mx.get_peak_memory() if mx else None,
                       'max_rss_bytes': resource.getrusage(resource.RUSAGE_SELF).ru_maxrss})
    except Exception:
        # Provider stack traces may contain prompt/filesystem details. Only safe codes cross the pipe;
        # the traceback goes to stderr, i.e. the private attempt worker.log.
        traceback.print_exc()
        emit('error', code='music_worker_failed', message='The music worker failed. Verify its pinned runtime and complete prepared model inventory.')
        return 1
    return 0


if __name__ == '__main__': sys.exit(main())
