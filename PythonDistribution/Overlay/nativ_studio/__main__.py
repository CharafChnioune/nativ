"""One native Studio step per process. Only Amsi can run MLX and authorize tools."""

from __future__ import annotations

import json
import os
from pathlib import Path
import sys
import tempfile


MAX_FRAME = 16 * 1024 * 1024


class ProtocolError(Exception):
    pass


def read_frame(expected: set[str]) -> dict[str, str]:
    line = sys.stdin.buffer.readline(MAX_FRAME + 1)
    if not line.endswith(b"\n") or len(line) > MAX_FRAME:
        raise ProtocolError
    try:
        value = json.loads(line)
    except ValueError as error:
        raise ProtocolError from error
    if not isinstance(value, dict) or set(value) != expected:
        raise ProtocolError
    if not all(isinstance(item, str) and item.strip() for item in value.values()):
        raise ProtocolError
    return value


def send_frame(channel, kind: str, text: str) -> None:
    data = json.dumps({"kind": kind, "text": text}, ensure_ascii=False).encode("utf-8") + b"\n"
    if len(data) > MAX_FRAME:
        raise ProtocolError
    channel.write(data)
    channel.flush()


def offline(event, args):
    # A model, tool or telemetry transport must never be reached through Python.
    if event in {"socket.connect", "socket.bind", "socket.getaddrinfo", "socket.gethostbyname",
                 "socket.gethostbyaddr", "socket.getnameinfo", "socket.sendto", "socket.sendmsg",
                 "subprocess.Popen", "os.exec", "os.posix_spawn", "os.system"}:
        raise PermissionError("Studio requires the native Amsi broker")


def execute(request: dict[str, str], channel) -> str:
    # Only this child sees the separately pinned additions to the MLX distribution.
    vendor = Path(sys.prefix) / "studio"
    sys.path.insert(0, str(vendor))
    from crewai import Agent, BaseLLM, Crew, Task

    class LocalMLX(BaseLLM):
        def supports_function_calling(self):
            return False

        def call(self, messages, **kwargs):
            if kwargs.get("tools") or kwargs.get("available_functions"):
                raise ProtocolError
            # CrewAI prepares the task. The native runner chooses the model and
            # applies its context, admission, routing and tool policies.
            prompt = messages if isinstance(messages, str) else "\n\n".join(
                message["content"] for message in messages
            )
            send_frame(channel, "model", prompt)
            return read_frame({"answer"})["answer"]

    agent = Agent(
        role=request["role"], goal=request["goal"],
        backstory="Je werkt aan één opdracht in Amsi Nativ.",
        llm=LocalMLX(model="amsi-mlx", provider="amsi"),
        allow_delegation=False, tools=[], max_iter=1, max_retry_limit=0,
    )
    task = Task(description=request["input"], agent=agent,
                expected_output="Volg de gevraagde taal en uitvoerindeling exact.")
    result = Crew(agents=[agent], tasks=[task], memory=False, cache=False,
                  verbose=False, tracing=False, share_crew=False).kickoff()
    return result.raw


def main(channel) -> None:
    # CrewAI's transient execution log belongs to this task alone. The parent
    # also removes its private working directory after cancellation or a crash.
    with tempfile.TemporaryDirectory(prefix="crew-") as home:
        previous = os.getcwd()
        os.chdir(home)
        tempfile.tempdir = home  # CrewAI creates locks in Python's cached temp directory.
        os.environ.clear()
        os.environ.update(
            PATH="/usr/bin:/bin", LANG="en_US.UTF-8", HOME=home, TMPDIR=home,
            CREWAI_STORAGE_DIR=home, PYTHON_DOTENV_DISABLED="1",
            CREWAI_DISABLE_TELEMETRY="true", CREWAI_DISABLE_TRACKING="true",
            CREWAI_TRACING_ENABLED="false", OTEL_SDK_DISABLED="true",
        )
        sys.addaudithook(offline)
        try:
            request = read_frame({"role", "goal", "input"})
            answer = execute(request, channel)
        finally:
            os.chdir(previous)
    if not answer or not answer.strip():
        raise ProtocolError
    send_frame(channel, "result", answer)


if __name__ == "__main__":
    # Keep framework diagnostics and model text out of the protocol and logs.
    with os.fdopen(os.dup(1), "wb") as channel:
        os.dup2(2, 1)
        try:
            main(channel)
        except Exception as error:
            code = ("runtime" if isinstance(error, ImportError) else
                    "format" if isinstance(error, ProtocolError) else "execution")
            send_frame(channel, "error", code)
            sys.exit(1)
