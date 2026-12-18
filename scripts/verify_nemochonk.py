"""Offline acceptance test for one downloaded Nano checkpoint, using the packaged interpreter."""
import argparse
import asyncio
import base64
import io
import json
import os
from pathlib import Path
import secrets
import tempfile
import time


def check(response):
    if response.status_code != 200:
        raise RuntimeError(f"{response.request.url.path} returned {response.status_code} {response.text[:400]}")
    return response


def streamed_choices(response):
    for line in response.text.splitlines():
        if line == "data: [DONE]":
            return
        if line.startswith("data: "):
            chunk = json.loads(line[6:])
            if "error" in chunk:
                raise RuntimeError(chunk["error"])
            yield from chunk.get("choices", [])
    raise RuntimeError("The chat stream did not finish")


def streamed_content(response):
    return "".join(choice["delta"].get("content") or "" for choice in streamed_choices(response))


async def verify_tool_call(client, model):
    """Exercise the chat app's streamed Mistral parser and tool-result template without external tools."""
    messages = [
        {"role": "system", "content": "Use the library lookup tool for all shelf requests. Never guess a shelf."},
        {"role": "user", "content": "Call lookup_shelf exactly once for title Atlas. Once the tool returns, "
                                   "reply with only its shelf code."},
    ]
    function = dict(name="lookup_shelf", description="Look up shelf code for a book",
                    parameters=dict(type="object", properties={"title": {"type": "string"}}, required=["title"]))
    payload = dict(model=model, messages=messages, temperature=0, max_tokens=384, enable_thinking=False,
                   tools=[dict(type="function", function=function)], tool_choice="auto", stream=True, resumable=True)

    async def turn():
        response = check(await client.post("/v1/chat/completions", json=payload))
        return list(streamed_choices(response))

    first = await turn()
    calls = [call for choice in first for call in choice["delta"].get("tool_calls") or []]
    if not calls or not any(c.get("finish_reason") == "tool_calls" for c in first):
        raise RuntimeError("Expected a structured tool call")
    ids = [call["id"] for call in calls if call.get("id")]
    name = "".join(call["function"].get("name") or "" for call in calls)
    args = "".join(call["function"].get("arguments") or "" for call in calls)
    if len(ids) != 1 or name != "lookup_shelf" or json.loads(args) != {"title": "Atlas"}:
        raise RuntimeError("Expected exactly one lookup_shelf call for Atlas")
    code = "ZQ-" + secrets.token_hex(3).upper()
    call = dict(type="function", id=ids[0], function=dict(name=name, arguments=args))
    messages.append(dict(role="assistant", content="", tool_calls=[call]))
    messages.append(dict(role="tool", tool_call_id=ids[0], content=json.dumps({"shelf_code": code})))
    last = await turn()
    answer = "".join(c["delta"].get("content") or "" for c in last)
    if code not in answer or any(c["delta"].get("tool_calls") for c in last):
        raise RuntimeError("The assistant did not use the tool result")
    print("PASS streamed tool call and result", flush=True)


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
            await verify_tool_call(client, model)
        finally:
            check(await client.post("/v1/amsi/unload-idle", json={}))
            after = await memory()
            if after["loaded_models"] or after["reserved_bytes"] != before["reserved_bytes"]:
                raise RuntimeError("Memory reservation was not released")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", choices=["mistralai/NemoChonk-Nano-95B-A7B-Preview",
                                          "OpenUncensored/NemoChonk-Nano-95B-A7B-Uncensored",
                                          "Duckets/NemoChonk-Nano-95B-A7B-MLX-MXFP4"])
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as temp:
        asyncio.run(verify(args.model, Path(temp)))
