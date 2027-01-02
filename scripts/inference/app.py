#!/usr/bin/env python3
"""Opt-in Swift integration on an owned, authenticated loopback server and generated fixtures."""
from __future__ import annotations

import argparse
import array
import json
import os
from pathlib import Path
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

sys.path.insert(0,str(Path(__file__).resolve().parent))
import run
import translation

ROOT = Path(__file__).resolve().parents[2]
TESTS = {
    "translation":"TranslationRuntimeTests/testExplicitLocalRuntimeIntegration",
    "knowledge":"KnowledgeQualificationTests/testRealFilesAreFoundThroughTheRealServer",
    "meeting":"AudioDiarizationTests/testDiarizedWordAlignmentWithRealServer",
    "summary":"AudioSummaryReferenceTests/testSavedMeetingSummaryWithLocalModel",
    "actions":"MeetingActionsTests/testTwoMeetingsWithLocalModel",
    "brief":"GenerationChatTests/testLocalModelProducesAnImageBrief",
    "compact":"ChatCompactionTests/testLiveCompactionAndReplay",
}


def meeting():
    parts = ["The team chose Thursday for the launch. The budget is 900 euros.",
             "I will send the final slides on Tuesday. Jordan will reserve the auditorium.",
             "We agreed to check the guest list on Wednesday and keep the original launch date."]
    turns = [dict(start=10*i, end=10*i+9, speakers=[i%2], text=part) for i,part in enumerate(parts)]
    return dict(id="fixture", recordedAt=0, updatedAt=0, durationSeconds=30, kind="meeting",
                transcript=" ".join(parts), diarization=dict(modelID="fixture", transcriptSegments=turns,
                speakerNames={"0":"Jordan","1":"Morgan"}, segments=[
                    dict(start=t["start"], end=t["end"], speaker=t["speakers"][0]) for t in turns]))


def start_server(runtime, tmp, hub, key, log):
    # Hand over the bound socket directly, so no unrelated listener can receive a fixture.
    with socket.socket() as listener:
        listener.bind(("127.0.0.1",0))
        listener.listen()
        port = listener.getsockname()[1]
        host = f"http://127.0.0.1:{port}"
        env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin",HOME=str(tmp),TMPDIR=str(tmp),
                   HF_HOME=str(tmp/"cache"),HF_HUB_CACHE=str(hub),HF_HUB_OFFLINE="1",
                   TRANSFORMERS_OFFLINE="1",HF_HUB_DISABLE_TELEMETRY="1",NATIV_INHERITED_SERVER_SOCKET="1",
                   NATIV_GENERATION_API_KEY=key,MLX_VLM_SERVER_API_KEY=key,
                   NATIV_GENERATION_ROOT=str(tmp/"jobs"),NATIV_COMPUTE_LEASE_PATH=str(tmp/"compute.lock"),
                   MLX_PLATFORM_ANALYTICS_DB_PATH=str(tmp/"analytics"))
        parent,child = socket.socketpair(type=socket.SOCK_DGRAM)
        with parent, child:
            parent.sendmsg([bytes([1])],[(socket.SOL_SOCKET,socket.SCM_RIGHTS,array.array("i",[listener.fileno()]))])
            process = subprocess.Popen([runtime/"python/bin/python3","-IB","-m","nativ_server",
                                        "--host","127.0.0.1","--port",str(port),"--max-kv-size","10000"],
                                       env=env,cwd=tmp,stdin=child,stdout=log,stderr=subprocess.STDOUT)
        # Match nativ_cluster. Darwin requires the original listener to survive the transfer.
        return process, host, listener.dup()


def memory(host, key):
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    request = urllib.request.Request(host+"/v1/amsi/memory", headers={"Authorization":"Bearer "+key})
    with opener.open(request,timeout=5) as response:
        return json.load(response)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--derived", type=Path, default=ROOT/"build/NativDevelopmentDerivedData")
    parser.add_argument("--out",type=Path,required=True,help="New private directory for logs and test bundle")
    parser.add_argument("--jobs", type=int, default=2, help="Bound Xcode build concurrency on a shared Mac")
    parser.add_argument("--tests", nargs="+",choices=TESTS, default=list(TESTS))
    parser.add_argument("--chat",default=run.MODELS["chat"])
    parser.add_argument("--embeddings",default=run.MODELS["embeddings"])
    args=parser.parse_args()
    out = args.out.resolve()
    out.mkdir(mode=0o700,parents=True,exist_ok=False)
    derived = args.derived.resolve()
    runtime = derived/"Build/Products/Debug/NativServerKit.framework/Versions/A/Resources/mlx-vlm-server"
    hub = Path.home()/".cache/huggingface/hub"
    hw = run.hardware()
    required = {}
    if set(args.tests) & {"summary","actions","brief","compact"}:
        required["chat"] = args.chat
    if "knowledge" in args.tests:
        required.update(embeddings=args.embeddings, speech="mlx-community/parakeet-tdt-0.6b-v3")
    if "meeting" in args.tests:
        required.update(diarization=run.MODELS["diarization"], stt="mlx-community/cohere-transcribe-2.0-8bit")
    models = {}
    for kind, selection in required.items():
        folder, label, reference = run.checkpoint(selection,hub)
        if sum(f.stat().st_size for f in folder.glob("*.safetensors")) > (hw["memory_gib"]-4)*2**30:
            parser.error(f"Choose a smaller installed {kind} checkpoint")
        models[kind] = reference
    with tempfile.TemporaryDirectory() as work, (out/"server.log").open("w") as log:
        tmp = Path(work)
        if "translation" in args.tests:
            source, _, _ = translation.checkpoint("default",hub)
            # TranslationRuntimeController explicitly requires a real directory, including in tests.
            subprocess.run(["/bin/cp","-cR",source,tmp/"model"],check=True)
        if set(args.tests) & {"translation","meeting"}:
            list(translation.synthetic_inputs(tmp))
            (tmp/"appointment-nl.wav").rename(tmp/"probe.wav")
            (tmp/"appointment-es.wav").rename(tmp/"probe-es.wav")
        (tmp/"record.json").write_text(json.dumps(meeting()))
        key = secrets.token_hex(32)
        server,host,listener = start_server(runtime,tmp,hub,key,log)
        try:
            deadline = time.monotonic() + 45
            while time.monotonic() < deadline:
                if server.poll() is not None:
                    raise RuntimeError("Owned server exited, see local server.log")
                try:
                    memory(host,key)
                    break
                except (OSError,urllib.error.URLError):
                    time.sleep(.25)
            else:
                raise TimeoutError("Server startup failed")
            variables = dict(INFERENCE_TEST_KEY=key,LFM_TEST_ROOT=tmp,
                             KNOWLEDGE_SERVER=host,KNOWLEDGE_EMBEDDING=models.get("embeddings",""),
                             AUDIO_TEST_SERVER=host,DIARIZED_ALIGNED_AUDIO=tmp/"probe.wav",
                             DIARIZED_ALIGNED_MODEL=models.get("stt",""),
                             SUMMARY_TEST_RECORD=tmp/"record.json",SUMMARY_TEST_OUTPUT=out/"summary.md",
                             SUMMARY_TEST_URL=host, SUMMARY_TEST_MODEL=models.get("chat",""),
                             ACTIONS_TEST_MODEL=models.get("chat",""), ACTIONS_TEST_KEY=key,ACTIONS_TEST_URL=host,
                             MEDIA_PLANNER_TEST_URL=host,MEDIA_PLANNER_TEST_MODEL=models.get("chat",""),
                             COMPACTION_TEST_URL=host,COMPACTION_TEST_MODEL=models.get("chat",""))
            if "knowledge" in args.tests:
                variables["KNOWLEDGE_SPEECH"]=models["speech"]
                if shutil.which("ffmpeg"):
                    variables["KNOWLEDGE_FFMPEG"]=shutil.which("ffmpeg")
            env = dict(os.environ, HF_HUB_OFFLINE="1",TRANSFORMERS_OFFLINE="1")
            env.update({"TEST_RUNNER_NATIV_"+k:str(v) for k,v in variables.items()})
            rev = run.command("git","-C",str(ROOT),"rev-parse","HEAD")
            bundle = out/"app.xcresult"
            command = ["xcodebuild","-project","Nativ.xcodeproj","-scheme","Nativ","-configuration","Debug",
                       "-jobs",str(max(1, args.jobs)),"-parallel-testing-enabled","NO",
                       "-derivedDataPath",derived,"-packageAuthorizationProvider","netrc",
                       "-disableAutomaticPackageResolution","-skipPackageUpdates","NATIV_PRODUCT_NAME=Nativ",
                       "NATIV_FORK_REVISION="+rev+"-dirty","CODE_SIGNING_ALLOWED=NO",
                       "NATIV_SKIP_PYTHON_RESOURCE_BUILD=YES","-resultBundlePath",bundle,
                       *["-only-testing:NativTests/"+TESTS[name] for name in args.tests],"test"]
            with (out/"xcode.log").open("w") as build:
                code = subprocess.run(command, cwd=ROOT, env=env, stdout=build,stderr=subprocess.STDOUT).returncode
            status = memory(host,key)
            summary = json.loads(run.command("xcrun","xcresulttool","get","test-results","summary","--path",str(bundle)))
            report = dict(hardware=hw, selected=args.tests, result=summary["result"], passed=summary["passedTests"],
                          skipped=summary["skippedTests"], failed=summary["failedTests"], fixture="synthetic",
                          resident=[{k:m.get(k) for k in ("kind","model","provider","estimated_bytes","selection")}
                                    for m in status["loaded_models"]])
            (out/"report.json").write_text(json.dumps(report,indent=2)+"\n")
            print(report["result"], report["passed"], "passed", report["skipped"], "skipped")
            return code or int(summary["passedTests"] != len(args.tests))
        finally:
            listener.close()
            if server.poll() is None:
                server.terminate()
                try:
                    server.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    server.kill()
                    server.wait()


if __name__=="__main__":
    sys.exit(main())
