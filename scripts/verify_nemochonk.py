"""Offline acceptance test for one downloaded Nano checkpoint, using the packaged interpreter."""
import argparse
import asyncio
import base64
import io
import json
import os
from pathlib import Path
import tempfile
import time


def check(response):
    if response.status_code != 200:
        raise RuntimeError(f"{response.request.url.path} returned {response.status_code} {response.text[:400]}")
    return response


def streamed_content(response):
    content = []
    for line in response.text.splitlines():
        if line == "data: [DONE]":
            return "".join(content)
        if line.startswith("data: "):
            chunk = json.loads(line[6:])
            if "error" in chunk:
                raise RuntimeError(chunk["error"])
            for choice in chunk.get("choices", []):
                content.append(choice["delta"].get("content") or "")
    raise RuntimeError("The chat stream did not finish")


async def verify(model, root):
    # Keep the normal machine-wide compute lease. Only the test's own caches and analytics are temporary.
    os.environ.update(HF_HUB_OFFLINE="1", HF_HUB_DISABLE_IMPLICIT_TOKEN="1", APC_ENABLED="1",
                      APC_DISK_PATH=str(root / "apc"), APC_CHECKPOINT_ENTRIES="3",
                      NATIV_GENERATION_ROOT=str(root / "jobs"), NATIV_GENERATION_API_KEY="test",
                      NATIV_PEER_SESSION="local-test", MLX_PLATFORM_ANALYTICS_DB_PATH=str(root / "analytics"))
    import httpx
    import nativ_server
    from nativ_generation.memory import checkpoint_estimate
    from PIL import Image

    app = nativ_server.base.app
    headers = {"Authorization": "Bearer test", "X-Amsi-Control": "local-test", "X-APC-Tenant": "chat"}
    image = io.BytesIO()
    Image.new("RGB", (140, 140), (0, 0, 248)).save(image, format="PNG")
    url = "data:image/png;base64," + base64.b64encode(image.getvalue()).decode()
    questions = [
        (False, "Wat is 7 maal 6? Geef uitsluitend het getal.", "42"),
        (True, "Wat is de hoofdstad van Frankrijk? Geef alleen de plaatsnaam.", "Parijs"),
        (True, [{"type": "image_url", "image_url": {"url": url}},
                {"type": "text", "text": "Welke kleur heeft dit vlak? Geef één Nederlands woord."}], "blauw"),
    ]
    async with app.router.lifespan_context(app), httpx.AsyncClient(
        transport=httpx.ASGITransport(app=app), base_url="http://127.0.0.1", headers=headers
    ) as client:
        async def memory():
            result = check(await client.get("/v1/amsi/memory")).json()
            print(json.dumps({key: result[key] for key in ("capacity_bytes", "pressure", "reserved_bytes",
                              "active_mlx_bytes", "peak_mlx_bytes", "idle_timeout_seconds")}), flush=True)
            return result

        entries = check(await client.get("/v1/models")).json()["data"]
        if not any(item["id"] == model for item in entries):
            raise RuntimeError(f"Download {model} in Discover first")
        before = await memory()
        if before["loaded_models"] or before["idle_timeout_seconds"] != 900:
            raise RuntimeError("Unexpected preload or idle timeout")
        print(model, checkpoint_estimate(model, "text_generation", context_tokens=4096), flush=True)
        try:
            for stream, question, expected in questions:
                start = time.monotonic()
                messages = [{"role": "system", "content": "Antwoord kort in het Nederlands."},
                            {"role": "user", "content": question}]
                payload = dict(model=model, messages=messages, temperature=0, max_tokens=256, stream=stream)
                response = check(await client.post("/v1/chat/completions", json=payload))
                answer = streamed_content(response) if stream else response.json()["choices"][0]["message"]["content"]
                if not answer or "[THINK]" in answer or "[/THINK]" in answer or expected.lower() not in answer.lower():
                    raise RuntimeError(f"Expected a visible answer containing {expected} without reasoning markers")
                print(f"PASS {expected} in {time.monotonic() - start:.2f} seconds", flush=True)
                if len((await memory())["loaded_models"]) != 1:
                    raise RuntimeError("Expected one resident model")
        finally:
            check(await client.post("/v1/amsi/unload-idle", json={}))
            after = await memory()
            if after["loaded_models"] or after["reserved_bytes"] != before["reserved_bytes"]:
                raise RuntimeError("Memory reservation was not released")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", choices=["mistralai/NemoChonk-Nano-95B-A7B-Preview",
                                          "Duckets/NemoChonk-Nano-95B-A7B-MLX-MXFP4"])
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as temp:
        asyncio.run(verify(args.model, Path(temp)))
