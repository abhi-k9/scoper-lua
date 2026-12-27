"""Run two isolated editors against a controllable stdio language server."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time


def server(events):
    pid = os.getpid()

    def record(event, data=""):
        with (events / str(pid)).open("a", encoding="utf-8") as log:
            print(event, data, file=log)

    def hold():
        deadline = time.monotonic() + 15
        while (events / "hold").exists():
            if time.monotonic() > deadline:
                raise TimeoutError("fixture release")
            time.sleep(0.01)

    record("spawn", json.dumps(sys.argv[3:]))
    while line := sys.stdin.buffer.readline():
        size = int(line.split(b":")[1])
        while sys.stdin.buffer.readline().strip():
            pass
        msg = json.loads(sys.stdin.buffer.read(size))
        method = msg.get("method")
        record(method)
        if method == "initialize" and (events / "fail-init").exists():
            sys.exit(17)
        if method == "exit":
            hold()
            return
        if method == "shutdown" and (events / "silent").exists():
            hold()
        if method == "test/crash":
            sys.exit(18)
        if "id" in msg:
            result = {"capabilities": {"textDocumentSync": 1}} if method == "initialize" else None
            data = json.dumps(dict(jsonrpc="2.0", id=msg["id"], result=result)).encode()
            sys.stdout.buffer.write(f"Content-Length: {len(data)}\r\n\r\n".encode() + data)
            sys.stdout.buffer.flush()


def alive(pid):
    if os.name != "nt":
        return Path(f"/proc/{pid}").exists()
    import ctypes
    kernel = ctypes.WinDLL("kernel32")
    kernel.OpenProcess.restype = ctypes.c_void_p
    handle = ctypes.c_void_p(kernel.OpenProcess(0x100000, False, pid))  # SYNCHRONIZE
    if not handle:
        return False
    try:
        return kernel.WaitForSingleObject(handle, 0) == 258
    finally:
        kernel.CloseHandle(handle)


def run(base):
    project = base / "project"
    subprocess.run(["git", "init", "-q", project], check=True)
    (project / "compile_commands.json").write_text("[]")
    exe = shutil.which("nvim")
    editors = []
    try:
        for role in ("peer", "reload"):
            home = base / role
            home.mkdir()
            env = dict(os.environ, HOME=str(home), USERPROFILE=str(home))
            for key in ("CACHE", "CONFIG", "DATA", "STATE"):
                env[f"XDG_{key}_HOME"] = str(home / key)
            editors.append(subprocess.Popen([
                exe, "--headless", "--noplugin", "-u", "NONE", "-i", "NONE",
                "-l", "validation/clangd_recovery.lua", sys.executable,
                str(Path(__file__).resolve()), str(base), role], env=env))
        assert editors[1].wait(timeout=60) == 0, "reload editor failed"
        (base / "done").touch()
        assert editors[0].wait(timeout=15) == 0, "peer editor failed"
    finally:
        (base / "reload" / "hold").unlink(missing_ok=True)
        (base / "done").touch()
        for editor in editors:
            # On a failed assertion, let the peer reap its server before
            # falling back to cleanup of the editor we launched.
            try:
                editor.wait(timeout=5)
            except subprocess.TimeoutExpired:
                editor.kill()
                editor.wait(timeout=5)
        pids = [int(p.name) for p in base.glob("*/*") if p.name.isdecimal() and p.is_file()]
        deadline = time.monotonic() + 5
        while any(map(alive, pids)) and time.monotonic() < deadline:
            time.sleep(0.02)
        print("Synthetic server PIDs:", pids)
        assert not any(map(alive, pids)), "surviving server"


if __name__ == "__main__":
    if sys.argv[1:2] == ["server"]:
        server(Path(sys.argv[2]))
    else:
        with tempfile.TemporaryDirectory() as directory:
            run(Path(directory).resolve())
