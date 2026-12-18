"""Incremental decoding adapted from Sahil Mahendrakar's Earlybird (MIT).

A hypothesis can change at any position. Guesses follow the end-of-text token
and never enter the transcript. Each stream owns all its audio and KV state.
"""

from dataclasses import dataclass
from math import prod

import mlx.core as mx
import mlx.nn as nn
import numpy as np


RATE = 16000
STEP = 1280  # 80 ms
FRAME = 80   # 5 ms
MAX_SAMPLES = 80 * RATE  # 50 encoder frames/s, 4096 positions including padding


@dataclass
class Update:
    time: float
    text: str
    words: list[tuple[str, float]]
    guess: list[tuple[str, float]]


class Stream:
    def __init__(self, model, guess):
        if guess not in (0, 1, 2):
            raise ValueError("Earlybird supports zero, one or two guesses")
        self.model = model
        self.n_guess = guess
        self.reset()

    def reset(self):
        self._closed = False
        self._count = 0
        self._buffer = np.empty(0, dtype=np.float32)
        self._tails = [mx.zeros((1, 4, channels)) for channels in (320, 640)]
        self._windows = [(mx.zeros((1, 0, 320)), 0) for _ in self.model.windows]
        self._cross = None
        self._final_frames = 0
        self._tokens, self._probs = [], []
        self._guesses, self._guess_probs = [], []

    def samples(self, audio):
        pcm = np.asarray(audio, dtype=np.float32)
        if pcm.ndim != 1 or not np.isfinite(pcm).all():
            raise ValueError("Expected finite 16 kHz mono PCM samples")
        if self._count + self._buffer.size + pcm.size > MAX_SAMPLES:
            raise ValueError("Earlybird utterance exceeds 80 seconds; start a new stream")
        return pcm

    def feed(self, audio):
        if self._closed:
            raise RuntimeError("Earlybird stream is finished")
        pcm = self.samples(audio)
        if self._buffer.size:
            pcm = np.concatenate((self._buffer, pcm))
        end = pcm.size // STEP * STEP
        updates = []
        for start in range(0, end, STEP):
            self.advance(pcm[start:start + STEP])
            updates.append(self.update())
        self._buffer = pcm[end:].copy()
        return updates

    def finish(self):
        if self._buffer.size:
            self.advance(self._buffer)
            self._buffer = np.empty(0, dtype=np.float32)
        self._closed = True
        return self.update()

    def transcribe(self, audio):
        """Batch recognition on a fresh stream. Avoid a full-length attention mask."""
        if self._closed or self._count or self._buffer.size:
            raise RuntimeError("Batch recognition needs an empty stream")
        pcm = self.samples(audio)
        block = 20 * STEP
        for i in range(0, pcm.size, block):
            part = pcm[i:i + block]
            self._count += len(part)
            if len(part) >= FRAME:
                self._encode(part)
                mx.eval(self._cross)
        self._closed = True
        if self._count >= 3 * STEP:
            self._decode(int(self._count / RATE * 6.5) + 4)
        return self.update().text

    def update(self):
        return Update(
            round(self._count / RATE, 3),
            self.model.tokenizer.decode(self._tokens).strip(),
            self._words(self._tokens, self._probs),
            self._words(self._guesses, self._guess_probs),
        )

    def _starts_word(self, token):
        return self.model.tokenizer.id_to_token(token).startswith("▁")

    def _words(self, tokens, probs):
        words = []
        start = 0
        for end in range(1, len(tokens) + 1):
            if end == len(tokens) or self._starts_word(tokens[end]):
                word = self.model.tokenizer.decode(tokens[start:end]).strip()
                if word:
                    words.append((word, prod(probs[start:end])))
                start = end
        return words

    def _embed(self, pcm):
        w = self.model.weights
        n = len(pcm) // FRAME
        x = mx.array(pcm[:n * FRAME]).reshape(1, n, FRAME)
        x = x - mx.mean(x, axis=-1, keepdims=True)
        x = x * mx.rsqrt(mx.mean(x * x, axis=-1, keepdims=True) + 1e-6)
        x = mx.arcsinh(mx.exp(w["encoder.embedder.comp.log_k"]) * x)
        x = nn.silu(w["encoder.embedder.linear.weight"](x))
        # Every nonterminal block has 16 frames, so both stride-2 convolutions
        # stay aligned. Save real input only; silence padding is provisional.
        for i in range(2):
            key = f"encoder.embedder.conv{i + 1}."
            x = mx.concatenate((self._tails[i], x), axis=1)
            self._tails[i] = x[:, n:n + 4]
            x = mx.conv1d(mx.pad(x, ((0, 0), (0, 4), (0, 0))), w[key + "weight"], stride=2)
            x = x + w[key + "bias"]
            if i == 0:
                x = nn.silu(x)
            n = (n + 1) // 2
        return x, n

    def _encode(self, pcm):
        x, real = self._embed(pcm)
        for i, (back, ahead) in enumerate(self.model.windows):
            history, pending = self._windows[i]
            start = history.shape[1] - pending
            x = mx.concatenate((history, x), axis=1)
            end = history.shape[1] + real
            # Keep just the left context and unfinished right edge. The new
            # output is that right edge recomputed, plus the incoming frames.
            complete = max(start, end - ahead)
            left = max(0, complete - (back - 1))
            self._windows[i] = (x[:, left:end], end - complete)
            x = self.model.encode_layer(i, x, start)
            real = complete - start

        # A previous provisional suffix must be replaced, not appended.
        cross = self.model.cross_attention(x, self._final_frames)
        if self._final_frames:
            cross = [
                tuple(mx.concatenate((a[:, :, :self._final_frames], b), axis=2)
                      for a, b in zip(previous, new))
                for previous, new in zip(self._cross, cross)
            ]
        self._final_frames += real
        self._cross = cross

    def _decode(self, limit):
        model = self.model
        cache = [None] * len(model.decoder)
        # Recheck the entire previous transcript in parallel. Resume greedy
        # decoding at the first mismatch, including corrections to old words.
        best, probs = model.decode([model.bos] + self._tokens, 0, cache, self._cross)
        keep = 0
        while keep < len(self._tokens) and best[keep] == self._tokens[keep]:
            keep += 1
        self._tokens = best[:keep]
        self._probs = probs[:keep]
        cache = [(k[:, :, :keep + 1], v[:, :, :keep + 1]) for k, v in cache]
        token, prob = best[keep], probs[keep]
        while token != model.eos and len(self._tokens) < limit:
            self._tokens.append(token)
            self._probs.append(prob)
            if len(self._tokens) == limit:
                break
            best, probs = model.decode([token], len(self._tokens), cache, self._cross)
            token, prob = best[0], probs[0]
        self._guesses, self._guess_probs = [], []
        if token != model.eos or not self.n_guess:
            return
        words = 0
        for i in range(4 * self.n_guess + 2):
            best, probs = model.decode([token], len(self._tokens) + 1 + i, cache, self._cross)
            token = best[0]
            if token == model.eos:
                break
            words += self._starts_word(token)
            if words > self.n_guess:
                break
            self._guesses.append(token)
            self._guess_probs.append(probs[0])

    def advance(self, pcm):
        self._count += len(pcm)
        if len(pcm) >= FRAME:
            self._encode(pcm)
        if self._count >= 3 * STEP and self._cross is not None:
            self._decode(int(self._count / RATE * 6.5) + 4)
