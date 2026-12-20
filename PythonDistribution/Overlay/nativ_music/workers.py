"""Owned one-job workers. Heavy imports happen only after the identity handshake.

The supervisor owns process groups, parent-death protection, cancellation and the
compute lease. Every engine is forced offline; installation is a separate action.
"""
from __future__ import annotations
from concurrent.futures import ThreadPoolExecutor
import contextlib
import hashlib
import importlib.metadata
import importlib.util
import json
import math
import os
from pathlib import Path
import resource
import secrets
import shutil
import sys
import traceback
import wave

ACE_MODEL_REVISION = '19671f406d603126926c1b7e2adc169acbcade22'
MINIMAX_MODEL_REVISION = 'd00a12c3c7f80eb66379dd02dd0f30ed0ce2d96e'
ACE_MLX_MODEL_REVISION = 'd4a0b288b83ebb7e25a8c0b32c573c22e134e8ee'
ACE_MUSIC = dict(profile='ace-music-v1-flash-local', revision='24af681c6be59f85cca8213a898de2e0b854ea04', steps=15)
RUNTIMES = {'acestep': 'acestep-1.5-ca1e85f', 'minimax_mlx': 'minimax-music3-mlx-0.6.4',
            'stable_audio_mlx': 'stable-audio-3-mlx-audio-0.6.10', 'acestep_mlx': 'acestep-xl-turbo-mlx-1e8264a',
            'ace_music_mlx': 'ace-music-v1-flash-mlx-audio-0.6.12'}
ACE_MLX = dict(profile='acestep-v15-xl-turbo-local', steps=8, shift=3.0)
# Stable Audio 3 profiles share one runtime: the profile picks the weights, pinned by their repository revision.
STABLE_MODELS = {'stable-audio-3-small-local': '48bf34ca57d6f5a2e37282602066210dc6ff3eac',
                 'stable-audio-3-medium-local': '834efd1f09288051f1b58e05de705ca298863da8'}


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
    paths = [(directory / name).resolve(strict=True) for name in receipt['files']]
    if any(not path.is_relative_to(directory) or not path.is_file() for path in paths):
        raise ValueError('Model inventory integrity check failed')
    with ThreadPoolExecutor(8) as pool:  # hashing releases the GIL: 23 GB in 2 s instead of 9
        if list(pool.map(digest, paths)) != list(receipt['files'].values()): raise ValueError('Model inventory integrity check failed')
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


def validate_results(results):
    """The one result an mlx_audio.music model returns: MiniMax-Music3 and Stable Audio 3 share this contract."""
    if len(results) != 1: raise ValueError('The model must return one completed result')
    result = results[0]
    audio = result.audio
    if result.sample_rate != 44100 or len(audio.shape) != 2 or audio.shape[1] != 2 or not audio.shape[0]:
        raise ValueError('The output must be 44.1 kHz stereo')
    # Conversion occurs in the worker only; parent never imports numpy/MLX.
    import numpy as np
    if not np.isfinite(np.asarray(audio)).all(): raise ValueError('The output contains non-finite samples')
    return audio, result.sample_rate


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
    audio, rate = validate_results(results)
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
    """Stable Audio 3 on mlx-audio's own implementation: the fixed post-trained profile, 8 steps without guidance."""
    profile = prepared.get('profile_id')
    if profile not in STABLE_MODELS: raise ValueError('Unknown Stable Audio profile')
    if importlib.metadata.version('mlx-audio') != '0.6.10': raise ValueError('Stable Audio runtime lock mismatch')
    model_path = verify_receipt(prepared['model_path'], profile, STABLE_MODELS[profile])
    from mlx_audio.music.utils import load_model
    from mlx_audio.audio_io import write
    emit('stage', stage='preparing')
    model = load_model(str(model_path))
    seed = request.get('seed', secrets.randbelow(2**31))
    emit('dispatch'); emit('stage', stage='generating')
    results = list(model.generate(text=request['prompt'], duration=request['duration_seconds'], steps=8, seed=seed, cfg_scale=1.0))
    audio, rate = validate_results(results)
    emit('stage', stage='writing_audio')
    write(output, audio, rate)
    return dict(seed=seed, steps=8, cfg_scale=1.0, sample_rate=rate, channels=2)


def run_ace_music(request, prepared, output, emit):
    """ACE Music V1 Flash on mlx-audio's own implementation: 8-bit language model, 15 solver steps, no guidance."""
    if importlib.metadata.version('mlx-audio') != '0.6.12': raise ValueError('ACE Music runtime lock mismatch')
    model_path = verify_receipt(prepared['model_path'], ACE_MUSIC['profile'], ACE_MUSIC['revision'])
    from mlx_audio.music.utils import load_model
    from mlx_audio.music.generate import generate_music
    emit('stage', stage='preparing')
    model = load_model(str(model_path))
    seed = request.get('seed', secrets.randbelow(2**31))
    emit('dispatch'); emit('stage', stage='generating')
    # Empty lyrics are the model's own instrumental mode; the duration is a ceiling it may end before.
    generate_music(request['prompt'], request.get('lyrics', ''), model, duration=request['duration_seconds'],
                   steps=ACE_MUSIC['steps'], seed=seed, output_path=output, verbose=False)
    with wave.open(str(output), 'rb') as audio:
        if (audio.getframerate(), audio.getnchannels()) != (48000, 2) or not audio.getnframes():
            raise ValueError('The output must be 48 kHz stereo')
    return dict(seed=seed, steps=ACE_MUSIC['steps'], duration_semantics='ceiling', sample_rate=48000, channels=2)


def ace_mlx_sizes(config):
    """(decoder, encoders): XL's decoder is wider than its encoders; the pinned MLX code builds every part at one size."""
    narrow = {key[len('encoder_'):]: config[key] for key in (
        'encoder_hidden_size', 'encoder_intermediate_size', 'encoder_num_attention_heads', 'encoder_num_key_value_heads')}
    return config, {**config, **narrow}


def decode_windows(frames, window=250, overlap=16):
    """(low, high, skip, keep) per window: decode latents[low:high] and keep `keep` frames after the first `skip`.

    16 frames of context on each side give the same samples as one pass, which needs 57 GB for three minutes."""
    return [(max(0, start - overlap), min(frames, start + window + overlap), min(start, overlap), min(window, frames - start))
            for start in range(0, frames, window)]


def run_ace_mlx(request, prepared, output, emit):
    """ACE-Step 1.5 XL Turbo on MLX, without its planner: measured, XL sings the given lyrics on its own."""
    source = Path(prepared['source_path']).resolve(strict=True)
    root = verify_receipt(prepared['model_path'], ACE_MLX['profile'], ACE_MLX_MODEL_REVISION)
    if not (source / 'mlx_audio/tts/models/ace_step/ace_step.py').is_file(): raise ValueError('Pinned ACE-Step MLX source is missing')
    sys.path.insert(0, str(source))
    import mlx.core as mx
    import mlx.nn as nn
    import numpy as np
    from mlx_audio.tts.models.ace_step import Model
    from mlx_audio.tts.models.ace_step.config import ModelConfig
    from mlx_audio.tts.models.ace_step.dit import DiTModel
    emit('stage', stage='preparing')
    wide, narrow = ace_mlx_sizes(json.loads((root / 'config.json').read_text()))
    model = Model(ModelConfig.from_dict(narrow))
    model.decoder = DiTModel(ModelConfig.from_dict(wide))
    model.decoder.condition_embedder = nn.Linear(narrow['hidden_size'], wide['hidden_size'])
    weights = {}
    for shard in sorted(root.glob('model-*.safetensors')): weights.update(mx.load(str(shard)))
    missing, unexpected = model.load_weights(weights, strict=False)
    del weights
    if missing or unexpected: raise ValueError('ACE-Step weights do not fit the pinned model code')
    model.decoder.set_dtype(mx.bfloat16)  # the original's precision: the same songs as float32 in 8 GB less
    # XL reads the voice colour from a token placed before the reference frames; the pinned code reads the first frame.
    # Replaced after loading: MLX drops a replaced layer from the weights it loads into.
    timbre = model.encoder.timbre_encoder
    embed, token = timbre.embed_tokens, timbre.special_token
    timbre.embed_tokens = lambda frames: mx.concatenate(
        [mx.broadcast_to(token, (frames.shape[0], 1, token.shape[-1])).astype(frames.dtype), embed(frames)], axis=1)
    Model.post_load_hook(model, root)
    # The pinned loader goes on without a part it cannot read, and would then sing noise.
    if model.vae is None or model.text_encoder is None or not (root / 'silence_latent.npy').is_file():
        raise ValueError('An ACE-Step model part did not load')
    mx.eval(model.parameters())
    decode = model.vae.decode
    def windowed(latents):
        pieces = []
        for low, high, skip, keep in decode_windows(latents.shape[1]):
            audio = decode(latents[:, low:high])
            scale = audio.shape[-1] // (high - low)
            pieces.append(audio[..., skip * scale:(skip + keep) * scale]); mx.eval(pieces[-1])
        audio = mx.concatenate(pieces, axis=-1)
        # Upstream's loudness: the peak at -1 dBFS, where the pinned code would clip.
        return audio * (10 ** (-1 / 20) / max(mx.abs(audio).max().item(), 1e-6))
    model.vae.decode = windowed
    seed = request.get('seed', secrets.randbelow(2**31))
    emit('dispatch'); emit('stage', stage='generating')
    results = list(model.generate(text=request['prompt'], lyrics='[Instrumental]' if request['instrumental'] else request['lyrics'],
        duration=float(request['duration_seconds']), seed=seed, num_steps=ACE_MLX['steps'], shift=ACE_MLX['shift'],
        use_lm=False, verbose=False))
    if len(results) != 1 or results[0].sample_rate != 48000: raise ValueError('ACE-Step must return one 48 kHz result')
    audio = np.asarray(results[0].audio.astype(mx.float32))
    if audio.ndim != 2 or audio.shape[1] != 2 or not audio.shape[0] or not np.isfinite(audio).all():
        raise ValueError('ACE-Step output must be finite stereo audio')
    emit('stage', stage='writing_audio')
    with wave.open(str(output), 'wb') as sink:
        sink.setnchannels(2); sink.setsampwidth(2); sink.setframerate(48000)
        sink.writeframes((audio * 32767).astype('<i2').tobytes())
    return dict(seed=seed, steps=ACE_MLX['steps'], shift=ACE_MLX['shift'], planner=False, duration_semantics='target',
                sample_rate=48000, channels=2)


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
        if provider != 'acestep' and importlib.util.find_spec('mlx'):  # bound MLX's buffer cache (see nativ_video.workers)
            importlib.import_module('mlx.core').set_cache_limit(4 << 30)
        with contextlib.redirect_stdout(sys.stderr):
            effective = dict(acestep=run_ace, minimax_mlx=run_minimax, stable_audio_mlx=run_stable,
                             acestep_mlx=run_ace_mlx, ace_music_mlx=run_ace_music)[provider](envelope['request'], prepared, output, emit)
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
