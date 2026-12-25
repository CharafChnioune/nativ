# Run one chat model on several Macs

Amsi Lab can use one Mac as the client and another as the inference server, or divide a single chat model's decoder layers between Macs. In automatic mode, a whole model that fits on one available Mac takes priority. Splitting increases the amount of usable model memory. It also introduces network traffic at every decoding step.

## Pair Macs

1. Connect the Macs to the same Tailscale account. Start the local Nativ server on each Mac.
2. On each Mac, open **Developer → MLX over Tailscale**, enable **Share models with my paired Macs**, and pair the other Mac. If you land on the integrations screen, press the second **Developer** button at the top. In Dutch the controls are **Ontwikkelaar → MLX via Tailscale → Modellen delen met mijn gekoppelde Macs → Koppelen**. The device card shows its inventory and current memory budget once both sides agree.
3. Choose **Automatic** under **Run inference on** and use Chat normally. The normal Chat Completions and Responses APIs remain the client interface.
4. To check a specific distributed model, expand **Plan a distributed chat model**, enter its Hugging Face repository and run the test. The preview uses a context of 4,096 tokens. The plan reports which consecutive layers each Mac would load, estimated RAM, file bytes and missing downloads. A forward pass only starts when a request uses the model.

The paired gateway listens on the Mac's Tailscale address, on TCP port 32490. Both the control requests and file transfers use the credential for that particular pair. The ring uses a dynamically allocated TCP port on each participating Mac's Tailscale address. Tailnet ACLs and host firewalls must permit connections between those Macs. The global server API key can remain different on each machine.

## Always use one Mac while connected

On the client, open **Developer → MLX over Tailscale → Run inference on** and choose the paired Mac with **local when offline**. Keep sharing on at both ends. The setting follows the approved device ID across restarts and address changes. A plain device name still pins the connection without fallback.

The authenticated model catalogue determines the destination for each new request. The client shows the host's models and sends chat, Studio, speech, translation, embeddings, ranking, images, music and video inference there. The client still handles its own permissions, microphone, display, files, job records and playback. It cannot serve as a worker for another Mac in this mode. Direct-only upstream mesh and distributed worker jobs must be started on the compute Mac.

If the connection drops, the client uses installed models only. Choose **Offline chat model** to provide a local substitute when your normal chat model is missing. The default is the smallest installed chat model. This substitution applies to the selected chat model only. Tasks such as indexing need the matching model. Once pairing recovers, the next request goes back to the host and the client releases idle models. The host being busy or missing a model returns an error. Requests that might have reached the host are never replayed automatically.

For a local API check, inspect the `X-Amsi-Route` response header on a chat request. Expect `peer` with the host online, `local` after closing its app and waiting for discovery, then `peer` again after restarting it.

## Find a model that fits

Open **Models → Discover**. The catalog requires evidence of an MLX release and model weights. A Safetensors tag alone is insufficient. Choose a quantization to narrow the results to a specific bit width. Each build is checked separately.

- **All MLX models** shows catalog matches regardless of available memory. Model metadata can be incomplete. This list is not a hardware qualification.
- **Fits this Mac** checks the current Mac's memory budget, model files and disk space. Start the local server to use this filter. Sharing can stay off.
- **Fits across Macs** requires an online, paired Mac. It checks the supported chat pipeline, pinned tensor layout, per-rank memory and file placement for a 4,096-token context. A model can appear here even if it also fits on one Mac. The **Use across Macs** button asks for permission to download missing files for that revision on first use and switches chat routing to **Distributed chat**. Revoke that permission or switch back to **Automatic** in Developer.

These are estimates for the current page. The fit checks use Hub metadata, including bounded reads of Safetensors headers for distributed placement. They do not load model weights or grant download permission. The filtered lists hide unverified variants. Refresh to check again after a device reconnects or a job finishes. The server repeats admission checks at execution time.

For managed local installs, launch the app once with `--amsi-pair <stable-device-id> <tailnet-ip>` on each Mac. It matches both fields to a unique online Mac belonging to the same Tailscale user and reports `AMSI_PAIR connected` only after a catalog exchange. This opts the named Macs into persistent model and prompt sharing. Use **Revoke** in Developer to remove a Mac.

The app remembers approved Tailscale device IDs and names. Each embedded server creates a separate X25519 key in memory for each approved Mac. The two servers exchange public keys over Tailscale and bind their session to both device IDs. Refreshing the model list preserves the session. Restarting a server, disabling sharing or revoking a device discards the corresponding local keys. A restart reconnects previously approved Macs automatically. Older Keychain entries for MLX pairing are left untouched and unused. No password or manual pairing command is needed after a local update.

## Placement, files and memory

- Each Mac reports RAM currently available for new work after its memory reserve and current allocations. Installed physical RAM and free disk space have separate fields. A rank reserves memory for its weights, its part of the KV cache and its working buffers.
- The reserve is 25% of physical RAM, at least 4 GiB and at most 16 GiB. Admission also checks the MLX recommended working set and current macOS memory pressure. Selection and inventory checks do not load model weights. At runtime, estimates, live allocations and pressure checks reduce risk. A running Metal kernel may have to finish before work can stop.
- Nativ reads the checkpoint configuration, weight index and safetensors headers. It considers the local Mac and reachable compatible peers, chooses the smallest viable rank count for the selected hosts, and assigns each decoder layer once. Each Mac also holds a copy of the embeddings, output head and other shared weights. A mixed safetensors file may contain weights from several ranks. File transfer estimates therefore differ from resident weight estimates.
- Each rank checks disk space for its missing files, reuses local files and requests any remaining files from paired peers by exact repository, commit and filename. When two nodes are paired only with the coordinator, the coordinator can relay a cached file. Receivers verify the pinned file size and digest before publishing it to their cache.
- If Hub files are still missing, the coordinator needs approval for that exact revision. The grant applies to the assigned files in that session. An automatic offline preview can use cached metadata; a manual lookup can read metadata from the Hub. Sparse rank downloads stay in the dedicated `nativ-cluster` cache alongside the regular Hub cache, so a partially staged model cannot appear as a complete new local download.
- A dedicated local MLX server serves a split model. The coordinating Mac samples the tokens and mirrors decoder steps through the MLX ring. This server permits one sequence and disables prefix caching, KV quantization and speculative decoding. Ordinary single-Mac loads retain their configured settings.
- A warm split is held for 15 minutes after the last completed request. An active stream keeps its ranks. Increased memory pressure can evict an idle split earlier. Releasing a session stops its owned workers and frees their reservations. Removing a peer pairing stops a cluster that depends on that peer. A node also releases its own worker when its coordinator disappears.

## Model support

The pinned `mlx-vlm` 0.8.6 supplies pipeline implementations for DeepSeek V2, V3, V3.2 and V4, GLM4-MoE and GLM4-MoE-Lite (including GLM-4.7-Flash), GLM-MoE-DSA, Kimi K2.5, Ministral 3 text, Muse Spark and Xing4. Actual placement also requires a complete pinned tensor layout, compatible forward arguments, enough memory on every rank and enough disk for the missing files. Each model and quantization needs its own hardware qualification.

Qwen, Gemma, Llama and Mistral 3 vision have no qualified pipeline in this version. They can still use a single Mac that supports and fits the model. Arbitrary local model directories can likewise be used on one Mac; a split needs a verifiable Hub-style repository and commit. Distributed chat currently targets text prompts. Vision, audio and other large inputs have separate inference and memory requirements.

## Why the fork keeps its own split code

mlx-vlm has its own cluster API since 0.8.5 (`/v1/cluster`, in `mlx_vlm/server/cluster.py` and `distributed*.py`). The owner asked to replace the fork's code with it (2026-12-23). Read in 0.8.6, it cannot serve two Macs of unequal size:

| mlx-vlm 0.8.6 | Where | What it means for a 128 GB and a 16 GB Mac |
| --- | --- | --- |
| One worker per Mac: a second node on the same device is refused as `duplicate_device`, and a launch wants one host per worker | `cluster.py` `register_node`, `distributed_launch.py` `validate_hosts` | More workers on the large Mac cannot make up for the equal shares below |
| Every worker gets the same share: `len(layers) // size` layers, or each weight matrix cut in `N` equal parts | `models/pipeline.py`, `shard` in each model | The small Mac must hold half of the model, so nothing splits that the large Mac does not run alone. The fork gives each Mac a range of layers sized to its free memory (`weighted_split` in `nativ_cluster_plan.py`) |
| A remote worker needs an SSH destination for weights and launch (`ssh_transport_required`) | `cluster.py` `config` | The fork's pairing needs no SSH between the Macs |

So `nativ_cluster.py`, `nativ_cluster_plan.py`, `nativ_cluster_transport.py` and `nativ_cluster_assets.py` stay. Look again when the library places layers by memory, or when the Macs are of equal size. Its fast link (`jaccl`, RDMA over Thunderbolt) is not available on the M3 Max: `rdma_ctl status` says `disabled` and the ports are Thunderbolt 4.

## Failure and recovery

The planning API returns a decision with `mode`, `repo`, `revision` and available rank details. Unavailable decisions include an actionable `code` and `reason`. Node routes return typed error details.

| Code | Recovery |
| --- | --- |
| `cluster_metadata_required`, `cluster_revision_mismatch` | Review the pinned revision and request a metadata lookup, or supply matching cached copies. |
| `cluster_model_unsupported` | Run this model on one Mac, or choose a supported pipeline model. |
| `cluster_insufficient_memory`, `insufficient_memory` | Reduce the context, free memory, or add suitable Macs. |
| `cluster_insufficient_disk` | Free storage on the named Mac or include a different node. |
| `cluster_download_approval_required` | Review the missing bytes and approve that revision, or make its files available on a paired Mac. |
| `compute_busy`, `cluster_busy` | Wait for the active job to finish or select another Mac. |
| `cluster_node_unreachable`, `cluster_node_lost`, `cluster_desync` | Check node status and connectivity, then retry with a fresh session. An interrupted generation ends with the original session. |

A partial startup releases every reservation it attempted. A second coordinator cannot replace an owned rank. The session renews its leases and uses fresh, private MLX processes when the topology changes. Rank connections use a per-session authenticator and verify the source address. The pinned MLX ring accepts IPv4 literals on loopback; a separate relay process carries the same ring traffic over IPv4 or IPv6 Tailscale.

## Validation

The original November 2026 two-Mac trial used an M3 Max with 128 GB, an M5 Air with 16 GB and a direct Tailscale path with 25 ms round-trip time. GLM-4.7-Flash 4-bit generated matching tokens at roughly 75 tokens/s on the host alone and 12.5–14.3 tokens/s across both Macs. These measurements predate protocol 2. A separate Qwen3.8 measurement used an mlx-lm probe outside Nativ's supported pipeline.

Run the planner and lifecycle suite with the system Python. The trillion-parameter simulations model 500 billion bytes of four-bit weights, then add shared weights, KV cache and per-rank workspaces for 3, 4, 8 and 16 Macs. They exercise planning without allocating the simulated checkpoint.

```sh
python3 -m unittest discover -s scripts/tests -p 'test_cluster*.py'
```

With the built runtime's `python3`, opt into the offline integration tests. They generate a small three-layer Ministral model with the bundled founder library and compare the normal greedy chat response with distributed chat and streaming on two and three ranks. In the three-rank test the planner receives a smaller capacity per node to exercise a one-layer allocation. All ranks run MLX in separate processes on the same Mac. The gateway test starts two full embedded servers, with the checkpoint initially on just one.

```sh
NATIV_CLUSTER_MLX_TEST=1 "$runtime_python" scripts/tests/test_cluster_runtime.py
NATIV_CLUSTER_MLX_TEST=1 "$runtime_python" scripts/tests/test_amsi_gateway.py
```

For a physical trial, generate the same fixture once and copy the resulting `models--nativ-qa--tiny-ministral` folder, preserving its relative symlinks, into the test Mac's Hugging Face cache. Use a fresh export location. Pair a second Mac with an empty fixture cache, select `nativ-qa/tiny-ministral` and compare the same temperature-zero request on one Mac and in split mode. Check the planned peer-transfer and Hub-download byte counts, stream a reply, then unload idle models and check both Macs' reservations.

```sh
"$runtime_python" scripts/tests/test_cluster_runtime.py --export ./cluster-fixture
```
