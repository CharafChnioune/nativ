"""MLX inference for the Earlybird-29M Moonshine Streaming checkpoint.

Adapted from Sahil Mahendrakar's release/earlybird/earlybird.py (MIT, see
LICENSE and NOTICE). mlx-audio's regular Moonshine has a different encoder.
Only the format of this pinned checkpoint is supported.
"""

import json
from pathlib import Path

import mlx.core as mx
import mlx.nn as nn
from tokenizers import Tokenizer


class _Packed:
    """Earlybird packs low nibble first and leaves each row's last group short."""

    def __init__(self, tensors, name, spec):
        self.bits = spec["bits"]
        self.group = spec["group"]
        self.width = spec["n"]
        self.scales = tensors[name + ".s"].astype(mx.float32)
        self.biases = tensors[name + ".z"].astype(mx.float32)
        rows, groups = self.scales.shape
        self.pad = groups * self.group - self.width
        if self.bits not in (4, 8) or self.group != 128 or self.width % 8 or not 0 <= self.pad < 128:
            raise ValueError(f"Invalid Earlybird quantization for {name}")
        # MLX affine uses the same codes in uint32 words. Pad input activations
        # with zeros so padding codes never contribute to a projection.
        codes = tensors[name + ".q"].view(mx.uint32).reshape(rows, -1)
        self.codes = mx.pad(codes, ((0, 0), (0, self.pad * self.bits // 32))) if self.pad else codes

    def rows(self, indices):
        return mx.dequantize(
            self.codes[indices], self.scales[indices], self.biases[indices],
            group_size=self.group, bits=self.bits,
        )[..., :self.width]

    def __call__(self, x):
        if self.pad:
            x = mx.pad(x, ((0, 0), (0, 0), (0, self.pad)))
        return mx.quantized_matmul(
            x, self.codes, self.scales, self.biases, group_size=self.group, bits=self.bits,
        )


def _load_weights(path):
    tensors, metadata = mx.load(str(path), return_metadata=True)
    spec = json.loads(metadata["earlybird"])
    weights = {}
    for key, entry in spec.items():
        name = key.removeprefix("model.")
        if entry["bits"] == 16:
            value = tensors[key].astype(mx.float32)
            if name.endswith(".gamma"):
                value = value + 1.0  # Moonshine Streaming encoder uses unit-offset LayerNorm
        else:
            value = _Packed(tensors, key, entry)
            if len(entry["shape"]) == 3:
                # The two small 8-bit kernels are stored [out, in, time].
                value = value.rows(slice(None)).reshape(entry["shape"]).transpose(0, 2, 1)
        weights[name] = value
    mx.eval([v if isinstance(v, mx.array) else vars(v) for v in weights.values()])
    return weights


def _heads(x):
    return x.reshape(1, -1, 8, 40).transpose(0, 2, 1, 3)


def _rope(x, offset):
    return mx.fast.rope(x, 32, traditional=True, base=10000.0, scale=1.0, offset=offset)


def _norm(x, weight):
    return mx.fast.layer_norm(x, weight, None, 1e-5)


class Earlybird:
    """Immutable model shared by independent live recognition streams."""

    @classmethod
    def from_pretrained(cls, local_path):
        root = Path(local_path)
        config = json.loads((root / "config.json").read_text())
        if (config.get("model_type"), config.get("hidden_size"), config.get("vocab_size")) != (
            "moonshine_streaming", 320, 19007
        ):
            raise ValueError("Expected the pinned Earlybird-29M Moonshine Streaming checkpoint")
        tokenizer = Tokenizer.from_file(str(root / "tokenizer.json"))
        if tokenizer.get_vocab_size() != config["vocab_size"]:
            raise ValueError("Earlybird tokenizer does not match checkpoint")
        return cls(config, tokenizer, _load_weights(root / "earlybird.safetensors"))

    def __init__(self, config, tokenizer, weights):
        self.tokenizer = tokenizer
        self.weights = weights
        self.windows = [(back, max(0, ahead - 1))
                        for back, ahead in config["encoder_config"]["sliding_windows"]]
        self.decoder = [f"decoder.layers.{i}." for i in range(config["num_hidden_layers"])]
        self.bos = config["decoder_start_token_id"]
        self.eos = config["eos_token_id"]

    def stream(self, guess=0):
        from .stream import Stream

        return Stream(self, guess)

    def transcribe(self, audio):
        """Decode 16 kHz mono samples once, using bounded encoder windows."""
        stream = self.stream()
        return stream.transcribe(audio)

    def _attention(self, prefix, q, k, v, mask=None):
        output = mx.fast.scaled_dot_product_attention(q, k, v, scale=40 ** -0.5, mask=mask)
        return self.weights[prefix + "o_proj.weight"](output.transpose(0, 2, 1, 3).reshape(1, -1, 320))

    def _mlp(self, prefix, x, gated):
        w = self.weights
        h = w[prefix + "mlp.fc1.weight"](x) + w[prefix + "mlp.fc1.bias"]
        if gated:
            value, gate = mx.split(h, 2, axis=-1)
            h = value * nn.silu(gate)
        else:
            h = nn.gelu(h)
        return w[prefix + "mlp.fc2.weight"](h) + w[prefix + "mlp.fc2.bias"]

    def encode_layer(self, index, x, start):
        """Recompute the nonfinal suffix of a local attention window."""
        w = self.weights
        layer = f"encoder.layers.{index}."
        attn = layer + "self_attn."
        h = _norm(x, w[layer + "input_layernorm.gamma"])
        q = _heads(w[attn + "q_proj.weight"](h[:, start:]))
        k = _heads(w[attn + "k_proj.weight"](h))
        v = _heads(w[attn + "v_proj.weight"](h))
        back, ahead = self.windows[index]
        positions = mx.arange(x.shape[1])
        distance = positions[start:, None] - positions[None, :]
        mask = (distance >= -ahead) & (distance < back)
        y = x[:, start:] + self._attention(attn, q, k, v, mask)
        return y + self._mlp(layer, _norm(y, w[layer + "post_attention_layernorm.gamma"]), False)

    def cross_attention(self, encoded, start):
        w = self.weights
        x = _norm(encoded, w["encoder.final_norm.gamma"])
        x = x + w["decoder.pos_emb.weight"].rows(slice(start, start + x.shape[1]))
        return [
            tuple(_heads(w[layer + "encoder_attn." + p + "_proj.weight"](x)) for p in ("k", "v"))
            for layer in self.decoder
        ]

    def decode(self, tokens, offset, cache, cross):
        """Greedy choices and their probabilities for one decoder pass."""
        w = self.weights
        embedding = w["decoder.embed_tokens.weight"]
        x = embedding.rows(mx.array(tokens))[None, :, :]
        for i, layer in enumerate(self.decoder):
            attn = layer + "self_attn."
            h = _norm(x, w[layer + "input_layernorm.weight"])
            q = _rope(_heads(w[attn + "q_proj.weight"](h)), offset)
            k = _rope(_heads(w[attn + "k_proj.weight"](h)), offset)
            v = _heads(w[attn + "v_proj.weight"](h))
            if cache[i] is not None:
                k = mx.concatenate((cache[i][0], k), axis=2)
                v = mx.concatenate((cache[i][1], v), axis=2)
            cache[i] = (k, v)
            x = x + self._attention(attn, q, k, v, "causal" if len(tokens) > 1 else None)
            attn = layer + "encoder_attn."
            h = _norm(x, w[layer + "post_attention_layernorm.weight"])
            q = _heads(w[attn + "q_proj.weight"](h))
            x = x + self._attention(attn, q, *cross[i])
            x = x + self._mlp(layer, _norm(x, w[layer + "final_layernorm.weight"]), True)
        logits = embedding(_norm(x, w["decoder.norm.weight"]))[0]
        best = mx.argmax(logits, axis=-1)
        probs = mx.take_along_axis(mx.softmax(logits, axis=-1), best[:, None], axis=-1)[:, 0]
        mx.eval(best, probs)
        return best.tolist(), probs.tolist()
