"""Local-only updater shipped as a sealed resource. The check never runs downloaded code."""
from __future__ import annotations

import argparse
import ctypes
import fcntl
import json
import os
import plistlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REPO = "CharafChnioune/nativ"
REMOTE = "https://github.com/" + REPO + ".git"
ID = "io.github.charafchnioune.nativ"
APP = Path("/Applications/Amsi Nativ.app")
CACHE = Path.home() / "Library/Caches" / ID / "LocalUpdates"
SUPPORT = Path.home() / "Library/Application Support" / ID
BACKUPS = SUPPORT.parent / (ID + ".backups")
GIT = ["/usr/bin/git", "-c", "credential.helper=", "-c", "http.followRedirects=false"]


def revision(value):
    if not re.fullmatch("[a-f0-9]{40}", value):
        raise ValueError("revision")
    return value


def app_change(path):
    # Unknown paths count as app changes. Never ignore resources within app packages.
    return not (path.startswith(("website/", "Docs/", "docs/", "Tests/", "scripts/tests/",
                                 "scripts/benchmarks/", ".github/"))
                or path == "Configuration/UpstreamBaseline.json"
                or "/" not in path and path.lower().endswith((".md", ".rst")))


def run(*args, cwd=None, timeout=120):
    return subprocess.check_output(args, cwd=cwd, timeout=timeout, text=True).strip()


def head():
    return revision(run(*GIT, "ls-remote", "--exit-code", REMOTE, "refs/heads/main",
                        timeout=25).split()[0])


def app_diff(source, old, new):
    revision(old)
    revision(new)
    if subprocess.run([*GIT, "merge-base", "--is-ancestor", old, new], cwd=source).returncode:
        raise ValueError("diverged")
    paths = subprocess.check_output([*GIT, "diff", "--no-renames", "--name-only", "-z", old, new],
                                    cwd=source).split(b"\0")
    return any(app_change(os.fsdecode(path)) for path in paths if path)


def inspect_main(source, old, approved=None):
    revision(old)
    target = head()
    if approved and target != revision(approved):
        raise ValueError("changed")
    if target == old:
        return target, False
    run(*GIT, "clone", "--no-checkout", "--no-tags", "--single-branch", "--branch", "main",
        REMOTE, source, timeout=300)
    if run(*GIT, "rev-parse", "HEAD", cwd=source) != target:
        raise ValueError("changed")
    return target, app_diff(source, old, target)


def latest_release():
    # GitHub's public latest-release redirect also works when the anonymous API quota is exhausted.
    try:
        destination = run("/usr/bin/curl", "-q", "-fsS", "--max-time", "8", "-o", "/dev/null",
                          "-w", "%{redirect_url}", "https://github.com/Neywa-Labs/nativ/releases/latest")
        match = re.fullmatch(r"https://github\.com/Neywa-Labs/nativ/releases/tag/(v?\d+\.\d+\.\d+)", destination)
        if match:
            return match[1]
    except (OSError, subprocess.SubprocessError):
        pass
    return ""


def verified(app, sha):
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    if (app.is_symlink() or info.get("CFBundleIdentifier") != ID
            or info.get("NativForkRepository") != REPO or info.get("NativForkRevision") != revision(sha)):
        raise ValueError("identity")
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", app)
    details = subprocess.check_output(["/usr/bin/codesign", "-d", "-r-", app],
                                      text=True, stderr=subprocess.STDOUT)
    leaf = re.search(r'designated => identifier "' + re.escape(ID) + r'" and certificate leaf = H"([a-fA-F0-9]{40})"$',
                     details, flags=re.MULTILINE)
    if not leaf:
        raise ValueError("signature")
    return leaf[1].lower()


def verify_pair(app, old, target):
    if verified(APP, old) != verified(app, target):
        raise ValueError("signature")
    if not plistlib.loads((app / "Contents/Info.plist").read_bytes()).get("NativLocalUpdates"):
        raise ValueError("identity")


def build(source, target, job):
    if not all(shutil.which(x) for x in ("xcodegen", "cmake", "python3", "xcodebuild", "swift")):
        raise ValueError("tools")
    if shutil.disk_usage(job).free < 25 * 1024**3:
        raise ValueError("space")
    if not os.access(APP.parent, os.W_OK):
        raise ValueError("permission")
    run(*GIT, "checkout", "--detach", target, cwd=source)
    status = job / "stage"
    with (job / "build.log").open("w") as log:
        proc = subprocess.Popen(["/bin/bash", "scripts/build_local_update.sh", target, str(status)],
                                cwd=source, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            while proc.poll() is None:
                if (job / "cancel").exists():
                    raise ValueError("cancelled")
                time.sleep(0.5)
            if proc.returncode:
                raise ValueError("build")
        finally:
            if proc.poll() is None:
                os.killpg(proc.pid, signal.SIGTERM)
                try:
                    proc.wait(20)
                except subprocess.TimeoutExpired:
                    os.killpg(proc.pid, signal.SIGKILL)
                    proc.wait()
    candidate = Path((job / "stage.app").read_text().strip()).resolve()
    if source.resolve() not in candidate.parents or candidate.name != "Nativ.app":
        raise ValueError("identity")
    candidate.rename(job / "Nativ.app")


def swap(left, right):
    # Darwin renamex_np(RENAME_SWAP) is atomic, including when a rename would fail.
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.renamex_np(os.fsencode(left), os.fsencode(right), 2) != 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code))


def snapshot(destination):
    destination.mkdir(mode=0o700)
    if SUPPORT.is_dir():
        # Keep databases and user files together. Do not copy model/runtime downloads.
        for item in SUPPORT.iterdir():
            if item.name not in {"Diagnostics", "Generations", "compute-admission.lock"}:
                run("/bin/cp", "-cRp", item, destination / item.name)
        media = SUPPORT / "Generations"
        if media.is_dir():
            for item in media.glob("*.sqlite*"):
                relative = item.relative_to(SUPPORT)
                (destination / relative.parent).mkdir(parents=True, exist_ok=True)
                shutil.copy2(item, destination / relative)
    prefs = Path.home() / "Library/Preferences" / (ID + ".plist")
    if prefs.is_file():
        shutil.copy2(prefs, destination / prefs.name)


def running(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def app_pids():
    executable = str(APP / "Contents/MacOS/Nativ")
    rows = run("/bin/ps", "-axww", "-o", "pid=,comm=").splitlines()
    return {int(fields[0]) for row in rows if len(fields := row.split(None, 1)) == 2 and fields[1] == executable}


def stop_candidate(target):
    # Never signal a normal relaunch from the Dock, another copy or an unrelated process.
    for pid in app_pids():
        args = run("/bin/ps", "-ww", "-p", str(pid), "-o", "command=")
        if "--amsi-verify-update " + target not in args:
            raise ValueError("busy")
        for sig in (signal.SIGTERM, signal.SIGKILL):
            if pid not in app_pids():
                break
            os.kill(pid, sig)
            for _ in range(50):
                time.sleep(0.1)
                if not running(pid):
                    break
    if app_pids():
        raise ValueError("busy")


def launch_and_verify(target):
    ready = CACHE / ("ready-" + revision(target))
    ready.unlink(missing_ok=True)
    run("/usr/bin/open", "-n", APP, "--args", "--amsi-verify-update", target, timeout=20)
    for seconds in range(90):
        time.sleep(1)
        if seconds > 5 and not app_pids():
            break
        if ready.is_file():
            pid = int(ready.read_text())
            ready.unlink()
            time.sleep(4)
            if app_pids() == {pid}:
                verified(APP, target)
                return
            break
    raise ValueError("startup")


def replace(candidate, old, target, backup):
    verify_pair(candidate, old, target)
    if app_pids():
        raise ValueError("busy")
    snapshot(backup / "Data")
    if app_pids():
        raise ValueError("busy")
    swap(APP, candidate)
    try:
        launch_and_verify(target)
    except Exception:
        stop_candidate(target)
        swap(APP, candidate)
        verified(APP, old)
        (CACHE / "rollback").write_text(str(backup))
        run("/usr/bin/open", APP)
        raise
    candidate.rename(backup / "Previous.bundle")


def install(job, old, target, pid):
    for _ in range(120):
        if not running(pid):
            break
        time.sleep(0.5)
    else:
        raise ValueError("busy")
    with (CACHE / "install.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        try:
            BACKUPS.mkdir(mode=0o700, exist_ok=True)
            backup = Path(tempfile.mkdtemp(prefix=old[:10] + "-", dir=BACKUPS))
            replace(job / "Nativ.app", old, target, backup)
        except Exception:
            if not (CACHE / "rollback").exists() and not app_pids():
                (CACHE / "rollback").write_text(str(job))
                run("/usr/bin/open", APP)
            raise


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=["check", "prepare", "install"])
    parser.add_argument("job", type=Path)
    parser.add_argument("old")
    parser.add_argument("target", nargs="?")
    parser.add_argument("pid", type=int, nargs="?")
    args = parser.parse_args()
    job = args.job.resolve()
    if job.parent != CACHE.resolve() or not job.is_dir():
        raise ValueError("job")
    os.environ.update(GIT_TERMINAL_PROMPT="0", GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1")
    if args.command == "install":
        return install(job, revision(args.old), revision(args.target), args.pid)
    with tempfile.TemporaryDirectory(dir=job) as work:
        source = Path(work) / "source"
        target, available = inspect_main(source, args.old, args.target)
        if args.command == "check":
            result = dict(sha=target, available=available, release=latest_release())
            (job / "result.json").write_text(json.dumps(result))
        else:
            if not available or args.target != target:
                raise ValueError("changed")
            verified(APP, args.old)
            build(source, target, job)
            verify_pair(job / "Nativ.app", args.old, target)
            if head() != target:
                raise ValueError("changed")


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        print(str(error) if isinstance(error, ValueError) else type(error).__name__, file=sys.stderr)
        sys.exit(1)
