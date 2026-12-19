import hashlib
import io
import json
import os
import sys
import tempfile
import threading
import time
import unittest
from contextlib import contextmanager
from pathlib import Path
from unittest.mock import Mock, patch

OVERLAY = Path(__file__).resolve().parents[2] / "PythonDistribution/Overlay"
sys.path.insert(0, str(OVERLAY))
import nativ_cluster as cluster
import nativ_cluster_assets as assets
from nativ_cluster_plan import ClusterError, decide, layer_range
from nativ_generation.memory import model_estimate

GIB = 1 << 30
SHA = "a" * 40
REPO = "example/test"
CONFIG = {"model_type": "deepseek_v3", "num_hidden_layers": 128, "num_key_value_heads": 4,
          "num_attention_heads": 64, "hidden_size": 8192, "max_position_embeddings": 65536}


def candidates(capacities):
    return [{"local": i == 0, "node": None if i == 0 else f"http://100.64.0.{i}",
             "capacity": v, "cached": True} for i, v in enumerate(capacities)]


class PlacementTests(unittest.TestCase):
    def plan(self, capacities, force=False, config=CONFIG, per=None):
        # One trillion parameters at four bits: exact bytes, independent of any downloaded model.
        per = per or {i: 500_000_000_000 // 128 for i in range(128)}
        return decide(REPO, SHA, config, per, 2 * GIB, candidates(capacities), model_estimate, 4096, force)

    def test_one_trillion_parameters_three_four_eight_and_sixteen_ranks(self):
        for count in (3, 4, 8, 16):
            with self.subTest(count=count):
                # Include per-rank shared weights, KV and rank-specific workspaces.
                capacity = int((500_000_000_000 / count + 2 * GIB) * 1.25 + 2 * GIB)
                decision = self.plan([capacity] * count)
                self.assertEqual(decision["mode"], "split", decision)
                self.assertEqual(len(decision["ranks"]), count)
                ranges = sorted((r["start_layer"], r["end_layer"]) for r in decision["ranks"])
                self.assertEqual([i for a,b in ranges for i in range(a,b)], list(range(128)))
                for r in decision["ranks"]:
                    self.assertGreater(r["estimated_bytes"], r["weight_bytes"])
                    self.assertLessEqual(r["estimated_bytes"], capacity)

    def test_prefer_single_mac_and_skip_extra_nodes(self):
        self.assertEqual(self.plan([800*GIB, 8*GIB])["mode"], "local")
        self.assertEqual(self.plan([100*GIB, 800*GIB])["mode"], "peer")
        decision = self.plan([320*GIB, 320*GIB, 16*GIB])
        self.assertEqual(len(decision["ranks"]), 2)
        self.assertEqual(self.plan([8*GIB]*16)["code"], "cluster_insufficient_memory")

    def test_auto_output_fits_the_largest_window_across_both_reserved_ranks(self):
        sizes = {f"language.layers.{i}.a": GIB for i in range(2)}
        metadata = dict(repo=REPO, revision=SHA, config=dict(CONFIG, num_hidden_layers=2),
                        sizes=sizes, weight_map={k: "model.safetensors" for k in sizes},
                        files={"model.safetensors": {"size": 2*GIB}}, present=["model.safetensors"])
        # 1 GiB weights, 512 MiB workspace, 2048 bytes per context token per rank.
        capacity = GIB + GIB//2 + 2048*12345 + 1
        remote = dict(node="peer", capacity=capacity, disk=10*GIB, busy=False)
        with patch.object(cluster, "_local_meta", return_value=metadata), \
                patch.object(cluster, "capacity_bytes", return_value=capacity), \
                patch.object(assets, "free_disk", return_value=10*GIB), \
                patch.object(cluster, "_parallel", return_value=[(remote, metadata)]), \
                patch.object(cluster, "_remember", side_effect=lambda plan, *_: plan):
            explicit = cluster.plan_model(REPO, ["peer"], revision=SHA, context_tokens=65536, force_split=True)
            self.assertEqual(explicit["code"], "cluster_insufficient_memory")
            auto = cluster.plan_model(REPO, ["peer"], revision=SHA, context_tokens=65536,
                                      force_split=True, flexible=True)
            self.assertEqual(auto["mode"], "split")
            self.assertEqual(auto["context_tokens"], 12345)
            self.assertTrue(all(r["estimated_bytes"] <= capacity for r in auto["ranks"]))

    def test_explicit_split_checks_architecture_and_unavailable_host(self):
        self.assertEqual(self.plan([800*GIB]*2, force=True)["mode"], "split")
        data = dict(CONFIG, model_type="llama")
        self.assertEqual(self.plan([800*GIB]*2, config=data)["mode"], "local")
        self.assertEqual(self.plan([800*GIB]*2, force=True, config=data)["code"], "cluster_model_unsupported")
        self.assertEqual(self.plan([1, 200*GIB, 500*GIB])["code"], "cluster_insufficient_memory")

    def test_no_hub_without_consent_and_no_unpinned_retry(self):
        with patch.object(cluster, "_local_meta", return_value=None), patch.object(cluster, "capacity_bytes", return_value=0), \
             patch.object(assets, "hub_metadata", side_effect=AssertionError):
            plan = cluster.plan_model(REPO, [], revision=SHA, allow_hub=False)
            self.assertEqual((plan["code"], plan["revision"], plan["download_bytes"]),
                             ("cluster_metadata_required", SHA, None))
            with self.assertRaisesRegex(ClusterError, "revision"):
                cluster.plan_model("/cache/models--example--test/snapshots/" + SHA, [], revision="b"*40)

    def test_unapproved_split_refuses_before_leases(self):
        peers = Mock()
        peers.approved.return_value = False
        session = cluster.SplitSession({"repo": REPO, "revision": SHA, "download_bytes": 100,
                                        "ranks": [{"node": None}, {"node": "http://127.0.0.1"}]},
                                       {"repo": REPO, "revision": SHA}, [])
        with patch.dict(sys.modules, nativ_peers=peers), patch.object(cluster, "OwnedRank", side_effect=AssertionError):
            with self.assertRaises(ClusterError) as caught:
                session.start()
        self.assertEqual(caught.exception.as_dict()["download_bytes"], 100)
        self.assertEqual(caught.exception.code, "cluster_download_approval_required")


class AssetTests(unittest.TestCase):
    def test_exact_pinned_file_is_fetched_once_and_verified(self):
        data = b"small shard"
        digest = hashlib.sha256(data).hexdigest()
        meta = {"repo": REPO, "revision": SHA, "files": {"rank.safetensors": {"size": len(data), "digest": digest}}}
        with tempfile.TemporaryDirectory() as temp, patch.object(assets, "hub_cache", return_value=Path(temp) / "hub"):
            fetch = Mock(side_effect=lambda *_: io.BytesIO(data))
            for rank in ("a", "b"):
                path = assets.materialize(meta, meta["files"], Path(temp)/rank, ["peer"], fetch, False)
                self.assertEqual((path/"rank.safetensors").read_bytes(), data)
            self.assertEqual(fetch.call_count, 1)
            self.assertEqual(assets.local_served_file(REPO, SHA, "rank.safetensors").read_bytes(), data)
            self.assertIsNone(assets.local_served_file(REPO, "b"*40, "rank.safetensors"))
            self.assertIsNone(assets.local_served_file(REPO, SHA, "../rank.safetensors"))
            self.assertFalse((Path(temp)/"hub"/"models--example--test").exists())

    def test_corrupt_peer_cannot_publish_checkpoint(self):
        meta = {"repo": REPO, "revision": SHA, "files": {"rank.safetensors": {"size": 6, "digest": "9"*64}}}
        with tempfile.TemporaryDirectory() as temp, patch.object(assets, "hub_cache", return_value=Path(temp)/"hub"):
            with self.assertRaises(ClusterError):
                assets.materialize(meta, meta["files"], Path(temp)/"rank", ["peer"], lambda *_: io.BytesIO(b"broken"), False)
            self.assertIsNone(assets.cached_file(meta, "rank.safetensors"))

    def test_rank_checks_disk_before_any_fetch(self):
        meta = {"repo": REPO, "revision": SHA, "files": {"a.safetensors": {"size": 20, "digest": "a"*64}}}
        with tempfile.TemporaryDirectory() as temp, patch.object(assets, "hub_cache", return_value=Path(temp)/"hub"), \
             patch.object(assets, "free_disk", return_value=19):
            fetch = Mock(side_effect=AssertionError)
            with self.assertRaisesRegex(ClusterError, "cluster_insufficient_disk") as caught:
                assets.materialize(meta, meta["files"], Path(temp)/"rank", ["peer"], fetch, False)
            self.assertEqual(caught.exception.details, {"required_bytes":20, "available_bytes":19})
            fetch.assert_not_called()

    def test_paired_file_access_stays_inside_pinned_snapshot_and_its_blobs(self):
        with tempfile.TemporaryDirectory() as temp, patch.object(assets, "hub_cache", return_value=Path(temp)/"hub"):
            root = assets.hub_cache()/"models--example--test"
            snapshot = root/"snapshots"/SHA
            snapshot.mkdir(parents=True)
            external = Path(temp)/"outside"
            external.write_bytes(b"private")
            (snapshot/"config.json").symlink_to(external)
            self.assertIsNone(assets.local_served_file(REPO,SHA,"config.json"))
            (snapshot/"config.json").unlink()
            (snapshot/"config.json").write_text("{}")
            self.assertIsNotNone(assets.local_served_file(REPO,SHA,"config.json"))
            (snapshot/"client.json").write_text("{}")
            self.assertIsNone(assets.local_served_file(REPO,SHA,"client.json"))
            (root/"snapshots"/("b"*40)).symlink_to(snapshot,target_is_directory=True)
            self.assertIsNone(assets.local_served_file(REPO,"b"*40,"config.json"))

    def test_manifest_conflict_is_a_typed_error(self):
        a = {"repo": REPO, "revision": SHA, "weight_map": {}, "files": {}, "sizes": {"w": 4}}
        with self.assertRaisesRegex(ClusterError, "cluster_revision_mismatch"):
            assets.merge_metadata(a, dict(a, sizes={"w": 6}))


class LifecycleTests(unittest.TestCase):
    def test_idle_deadline_and_pressure_never_evict_an_active_stream(self):
        session = cluster.SplitSession({"ranks":[{"node":None}]}, {}, [])
        session.last_use = 100
        self.assertFalse(session._should_evict(999, "normal"))
        self.assertTrue(session._should_evict(1000, "normal"))
        self.assertTrue(session._should_evict(110, "warning"))
        session.users = 1
        self.assertFalse(session._should_evict(1100, "warning"))

    def test_foreign_host_cannot_preempt_renew_or_stop(self):
        state = cluster.NodeState()
        rank = Mock(owner="A", session="a"*32, amount=1024)
        rank.status.return_value = {"state": "serving"}
        rank.deadline = time.monotonic() + 50
        state.rank = rank
        for op in ("reserve", "join", "renew", "leave"):
            body = {"session": "b"*32, "estimated_bytes": 1024, "versions": {"protocol": 2}}
            with self.subTest(op=op), patch.object(cluster, "versions", return_value=body["versions"]):
                with self.assertRaisesRegex(ClusterError, "cluster_lease_mismatch"):
                    state.command(op, "B", body)
        rank.close.assert_not_called()
        self.assertEqual(state.command("leave", "A", {"session": "a"*32}), {"state": "idle"})
        rank.close.assert_called_once()

    def test_revoke_retires_owned_work_and_refuses_delayed_reserve(self):
        state = cluster.NodeState()
        state.rank = rank = Mock(owner="B")
        old = state.epoch("B")
        with patch.object(cluster, "_node", state):
            cluster.revoke("C")
            rank.close.assert_not_called()
            cluster.revoke("B")
        rank.close.assert_called_once()
        with self.assertRaisesRegex(ClusterError, "cluster_pair_revoked"):
            state.command("reserve", "B", {}, old)

    def test_expired_or_failed_rank_releases_and_reports_to_owner(self):
        state = cluster.NodeState()
        rank = Mock(owner="A", session="aa", deadline=0)
        rank.status.return_value = {"state": "connecting"}
        state.rank = rank
        self.assertEqual(state.status()["state"], "idle")
        rank.close.assert_called_once()
        with self.assertRaisesRegex(ClusterError, "cluster_lease_expired"):
            state.command("renew", "A", {"session":"aa"})

    def test_rank_must_fit_verified_weights_not_just_hosts_claim(self):
        job = {"split":[1,1],"rank":0,"weight_bytes":2,"estimated_bytes":2,"context_tokens":16}
        config = dict(CONFIG, num_hidden_layers=2)
        layout = {"config":config, "weight_map":{"model.layers.0.w":"a","model.layers.1.w":"b"},
                  "sizes":{"model.layers.1.w":800}}
        with self.assertRaisesRegex(ClusterError, "cluster_insufficient_memory"):
            cluster._verify_rank_layout(job, layout)

    def test_partial_join_is_rolled_back_even_after_lost_reply(self):
        dec = {"mode":"split", "repo":REPO, "revision":SHA, "split":[1,1,1], "context_tokens":4,
               "ranks":[{"node":node,"estimated_bytes":128} for node in [None,"http://127.0.0.1:8001","http://127.0.0.1:8002"]],
               "plan_id":"key", "download_bytes":0}
        meta = {"repo":REPO,"revision":SHA}
        calls=[]
        def remote(url, action, body, timeout, **_):
            calls.append((url,action))
            if action=="reserve" and url.endswith("2"):
                raise ClusterError("cluster_node_lost","disconnected")
            return {"endpoint":["127.0.0.1",9000]}
        fake=Mock();fake.inbound.getsockname.return_value=("127.0.0.1",7000)
        with patch.dict(cluster._decisions, key=(time.monotonic(),dec,meta,[])), \
             patch.object(cluster,"versions",return_value={"protocol":2}), patch.dict(sys.modules,nativ_peers=Mock()), \
             patch.object(assets,"save_layout"), patch.object(cluster,"OwnedRank",return_value=fake), patch.object(cluster,"_call",side_effect=remote):
            with self.assertRaisesRegex(ClusterError,"cluster_node_lost"):
                with cluster.use_split_backend(dec):
                    self.fail("unavailable session yielded a backend")
        self.assertIsNone(cluster.active_plan(REPO,4))
        self.assertEqual(sorted(url for url,op in calls if op=="leave"),sorted(r["node"] for r in dec["ranks"][1:]))
        fake.close.assert_called_once()
