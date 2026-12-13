"""Offline smoke test against the bundled MLX runtime. --export creates a portable HF-cache fixture."""
import argparse
import contextlib
import hashlib
import json
import os
from pathlib import Path
import secrets
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.request
from unittest.mock import patch

OVERLAY = Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay"
sys.path.insert(0, str(OVERLAY))
import nativ_cluster as cluster

REPO = "nativ-qa/tiny-ministral"
TOKENS = ["<pad>", "<unk>", "<eos>", "hello", "user", "assistant", "one", "two", "three",
          "four", "five", "six", "seven", "eight", "nine", "ten"]


def fixture(cache):
    """Emit real, tiny mlx-vlm weights with a separate safetensors file for each language layer."""
    import mlx.core as mx
    from mlx.utils import tree_flatten
    from mlx_vlm.models.ministral3 import Model, ModelConfig
    from tokenizers import Tokenizer, models, pre_tokenizers
    from transformers import PreTrainedTokenizerFast

    config = dict(model_type="ministral3", hidden_size=16, num_hidden_layers=3, intermediate_size=16,
                  num_attention_heads=2, num_key_value_heads=1, head_dim=8, rms_norm_eps=1e-5,
                  vocab_size=len(TOKENS), max_position_embeddings=1024, eos_token_id=2,
                  rope_parameters=dict(rope_type="default", rope_theta=10000., llama_4_scaling_beta=0.,
                                       original_max_position_embeddings=1024))
    with tempfile.TemporaryDirectory() as work:
        source = Path(work)
        (source / "config.json").write_text(json.dumps(config))
        vocab = {token: i for i, token in enumerate(TOKENS)}
        tokenizer = Tokenizer(models.WordLevel(vocab, unk_token="<unk>"))
        tokenizer.pre_tokenizer = pre_tokenizers.Whitespace()
        processor = PreTrainedTokenizerFast(tokenizer_object=tokenizer, pad_token="<pad>", unk_token="<unk>", eos_token="<eos>")
        processor.chat_template = "{% for message in messages %}{{ message['role'] }} {{message['content']}} {% endfor %}assistant "
        processor.save_pretrained(source)
        mx.random.seed(123)
        model = Model(ModelConfig.from_dict(config))
        weights = dict(tree_flatten(model.parameters()))
        groups, index = {}, {}
        for name, value in weights.items():
            layer = cluster.layer_of(name)
            filename = "shared.safetensors" if layer is None else f"layer-{layer}.safetensors"
            groups.setdefault(filename, {})[name] = value
            index[name] = filename
        for filename, group in groups.items():
            mx.save_safetensors(str(source / filename), group)
        (source / "model.safetensors.index.json").write_text(json.dumps({
            "metadata": {"total_size": sum(v.nbytes for v in weights.values())}, "weight_map": index}))
        files = {f.name: hashlib.sha256(f.read_bytes()).hexdigest() for f in sorted(source.iterdir())}
        # A local content-derived revision, never registered with or resolved through the Hub.
        revision = hashlib.sha1(json.dumps(files, sort_keys=True).encode()).hexdigest()
        root = Path(cache) / ("models--" + REPO.replace("/", "--"))
        root.mkdir(parents=True, exist_ok=False)
        blobs, snapshot = root / "blobs", root / "snapshots" / revision
        blobs.mkdir()
        snapshot.mkdir(parents=True)
        for name, digest in files.items():
            path = blobs / digest
            if not path.exists():
                shutil.copyfile(source / name, path)
            # Relative HF blob links stay valid after copying this folder to another Mac.
            (snapshot / name).symlink_to(Path("../..") / "blobs" / digest)
        (root / "refs").mkdir()
        (root / "refs/main").write_text(revision)
        return revision


def chat(endpoint, key, *, stream=False):
    data = {"model": REPO, "temperature": 0, "max_tokens": 3, "stream": stream,
            "messages": [{"role": "user", "content": "hello"}]}
    request = urllib.request.Request(endpoint + "/v1/chat/completions", data=json.dumps(data).encode(),
                                   headers={"Authorization": "Bearer " + key, "Content-Type": "application/json"})
    deadline = time.monotonic() + 40
    while True:
        try:
            response = urllib.request.urlopen(request, timeout=40)
            break
        except urllib.error.HTTPError as error:
            body = error.read().decode()
            if error.code == 503 and "model_loading" in body and time.monotonic() < deadline:
                time.sleep(.15)
                continue
            raise AssertionError(f"Chat returned HTTP {error.code}: {body}") from error
    with response:
        if stream:
            content = []
            for line in response:
                if line.startswith(b"data: ") and line.strip() != b"data: [DONE]":
                    choices = json.loads(line[6:])["choices"]
                    if choices:
                        content.append(choices[0]["delta"].get("content") or "")
            return "".join(content)
        return json.load(response)["choices"][0]["message"]["content"]


def wait_ready(endpoint, key, path, process):
    for _ in range(240):
        if process.poll() is not None:
            raise RuntimeError("The test server exited before becoming ready.")
        req = urllib.request.Request(endpoint + path, headers={"Authorization": "Bearer " + key})
        try:
            with urllib.request.urlopen(req, timeout=1):
                return
        except OSError:
            time.sleep(.1)
    raise RuntimeError("The test server did not become ready.")


def node_server(port):
    """Test-only HTTP host. Production cluster routes and workers run unchanged on loopback."""
    import uvicorn
    from fastapi import FastAPI, HTTPException
    from types import SimpleNamespace
    def authorize(request):
        value = request.headers.get("authorization", "")
        if not secrets.compare_digest(value, "Bearer " + os.environ["MLX_VLM_SERVER_API_KEY"]):
            raise HTTPException(401)
    app = FastAPI()
    cluster.install(SimpleNamespace(app=app, _require_management_api_key=authorize), SimpleNamespace())
    uvicorn.run(app, host="127.0.0.1", port=port, log_level="error")


@contextlib.contextmanager
def process(args, env, log):
    with open(log, "w") as file:
        child = subprocess.Popen([sys.executable, *args], env=env, stdout=file, stderr=subprocess.STDOUT)
        try:
            yield child
        finally:
            cluster._terminate(child)


@unittest.skipUnless(os.environ.get("NATIV_CLUSTER_MLX_TEST") == "1", "enable with the Mac's bundled MLX Python")
class RealClusterTests(unittest.TestCase):
    def test_native_mlx_ring_over_ipv4_ipv6_and_mixed_loopback(self):
        for ips in (("127.0.0.1", "127.0.0.1"), ("::1", "::1"), ("127.0.0.1", "::1")):
            with self.subTest(addresses=ips), tempfile.TemporaryDirectory() as work, contextlib.ExitStack() as stack:
                listeners = [stack.enter_context(cluster.transport.listener(ip)) for ip in ips]
                endpoints = [list(s.getsockname()[:2]) for s in listeners]
                workers = []
                for i, listener in enumerate(listeners):
                    folder = Path(work)/str(i)
                    folder.mkdir()
                    (folder/"job.json").write_text(json.dumps({"rank":i, "secret":"c9"*32, "endpoints":endpoints}))
                    env = dict(os.environ, PYTHONPATH=str(OVERLAY), PYTHONDONTWRITEBYTECODE="1",
                               NATIV_CLUSTER_DIR=str(folder), NATIV_CLUSTER_SOCKET=str(listener.fileno()),
                               NATIV_CLUSTER_PARENT=str(os.getpid()), MLX_HOSTFILE=str(folder/"hosts.json"), MLX_RANK=str(i))
                    relay = subprocess.Popen([sys.executable, "-m", "nativ_cluster", "--relay"], env=env, pass_fds=(listener.fileno(),))
                    stack.callback(cluster._terminate,relay)
                    for _ in range(500):
                        if (folder/"relay-ready").is_file() or relay.poll() is not None:
                            break
                        time.sleep(.01)
                    self.assertTrue((folder/"relay-ready").is_file())
                    script = ('import mlx.core as mx; g=mx.distributed.init(backend="ring",strict=True); '
                              'assert g.size()==2 and mx.distributed.all_sum(mx.array(1),group=g).item()==2')
                    child = subprocess.Popen([sys.executable, "-c", script], env=env)
                    stack.callback(cluster._terminate,child)
                    workers.append(child)
                for child in workers:
                    self.assertEqual(child.wait(timeout=12),0)

    def test_solo_and_split_openai_chat_and_stream_return_the_same_tokens(self):
        for ranks in (2, 3):
            with self.subTest(ranks=ranks):
                self._check_distribution(ranks)

    def _check_distribution(self, ranks):
        with tempfile.TemporaryDirectory(prefix="nativ-cluster-test-") as work:
            folder, key = Path(work), secrets.token_hex(16)
            env = dict(os.environ, HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1", APC_ENABLED="0",
                       HF_HUB_CACHE=str(folder/"host"/"hub"), NATIV_GENERATION_ROOT=str(folder/"host"/"generation"),
                       MLX_PLATFORM_ANALYTICS_DB_PATH=str(folder/"host"/"analytics"),
                       NATIV_COMPUTE_LEASE_PATH=str(folder/"host"/"compute.lock"), MLX_VLM_SERVER_API_KEY=key,
                       PYTHONPATH=str(OVERLAY), PYTHONDONTWRITEBYTECODE="1")
            with patch.dict(os.environ, env):
                revision = fixture(env["HF_HUB_CACHE"])
                roots = [folder / f"node-{n}" for n in range(1, ranks)]
                for root in roots:
                    shutil.copytree(folder/"host"/"hub", root/"hub", symlinks=True)
                with cluster.transport.listener("127.0.0.1") as port:
                    solo_port = port.getsockname()[1]
                solo_url = f"http://127.0.0.1:{solo_port}"
                args = ["-m", "nativ_server", "--host","127.0.0.1","--port",str(solo_port),
                        "--max-kv-size","128","--model",REPO]
                with process(args, env, folder/"solo.log") as solo:
                    wait_ready(solo_url, key, "/v1/models", solo)
                    baseline = chat(solo_url, key)
                self.assertEqual(len(baseline.split()), 3)
                # The host now needs a layer present only in the node's pinned cache.
                repo_folder = folder / "host" / "hub" / ("models--" + REPO.replace("/", "--"))
                missing = repo_folder / "snapshots" / revision / "layer-2.safetensors"
                digest = missing.resolve().name
                missing.resolve().unlink()
                missing.unlink()
                with contextlib.ExitStack() as stack:
                    nodes = []
                    for root in roots:
                        with cluster.transport.listener("127.0.0.1") as port:
                            node_port = port.getsockname()[1]
                        url = f"http://127.0.0.1:{node_port}"
                        node_env = dict(env, NATIV_CLUSTER_NODE="1", NATIV_GENERATION_ROOT=str(root/"generation"),
                                        NATIV_COMPUTE_LEASE_PATH=str(root/"compute.lock"), HF_HUB_CACHE=str(root/"hub"),
                                        MLX_PLATFORM_ANALYTICS_DB_PATH=str(root/"analytics"))
                        node = stack.enter_context(process([__file__, "--test-node", str(node_port)], node_env, root/"node.log"))
                        wait_ready(url, key, "/v1/cluster/status", node)
                        nodes.append(url)
                    stack.enter_context(patch.dict(os.environ, NATIV_CLUSTER_CONFIG=json.dumps({"nodes": nodes})))
                    plan = cluster.plan_model(REPO, context_tokens=128, force_split=True, revision=revision)
                    if ranks == 3:
                        # Give the planner room for just one of the three equal layers per
                        # rank. Every worker still checks and reserves its real RAM.
                        one_layer = min(r["estimated_bytes"] for r in plan["ranks"])
                        decide = cluster.decide

                        def constrained(repo, revision, config, per, shared, candidates, *args):
                            return decide(repo, revision, config, per, shared,
                                          [dict(c, capacity=one_layer) for c in candidates], *args)

                        with patch.object(cluster, "decide", constrained):
                            plan = cluster.plan_model(REPO, context_tokens=128, force_split=True, revision=revision)
                    self.assertEqual(len(plan["ranks"]), ranks, plan)
                    self.assertEqual((plan["mode"], plan["download_bytes"]), ("split", 0), plan)
                    self.assertGreater(plan["peer_transfer_bytes"], 0)
                    try:
                        with cluster.use_split_backend(plan) as endpoint:
                            self.assertEqual(chat(endpoint,cluster.split_api_key(plan)), baseline)
                            self.assertEqual(chat(endpoint,cluster.split_api_key(plan),stream=True), baseline)
                            self.assertFalse(cluster.release_split_backend(idle_only=True))
                        self.assertTrue(cluster.release_split_backend(idle_only=True))
                    finally:
                        cluster.release_split_backend()
                    for url in nodes:
                        self.assertEqual(cluster._call(url, "status")["state"], "idle")
                    self.assertFalse(list(folder.rglob("claim-*.json")))
                    self.assertTrue((folder/"host"/"nativ-cluster"/"blobs"/digest).is_file())
                    self.assertFalse(missing.exists())


if __name__ == "__main__":
    if "--export" in sys.argv:
        parser = argparse.ArgumentParser()
        parser.add_argument("--export", type=Path, required=True, metavar="CACHE_DIRECTORY")
        args = parser.parse_args()
        print(f"{REPO} @ {fixture(args.export)}")
    elif "--test-node" in sys.argv:
        node_server(int(sys.argv[-1]))
    else:
        unittest.main()
