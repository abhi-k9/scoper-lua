"""Direct, disposable clangd LSP reproduction. Requires Python 3.9+, no editor."""
import argparse
import asyncio
import json
from pathlib import Path
import shutil
import subprocess
import tempfile


async def exercise(child, root, files, wait_symbols):
    async def send(method, params=None, request_id=None):
        msg = dict(jsonrpc="2.0", method=method, params=params)
        if request_id is not None:
            msg["id"] = request_id
        data = json.dumps(msg).encode()
        child.stdin.write(f"Content-Length: {len(data)}\r\n\r\n".encode() + data)
        await child.stdin.drain()
        if request_id is None:
            return
        while True:
            header = await child.stdout.readuntil(b"\r\n\r\n")
            length = next(int(line.split(b":")[1]) for line in header.splitlines()
                          if line.lower().startswith(b"content-length:"))
            reply = json.loads(await child.stdout.readexactly(length))
            if reply.get("id") == request_id:
                if "result" not in reply:
                    raise RuntimeError(reply)
                return

    await send("initialize", dict(rootUri=root.as_uri(), capabilities={}), 1)
    await send("initialized", {})
    for index, path in enumerate(files, 2):
        text = path.read_text()
        doc = dict(uri=path.as_uri())
        await send("textDocument/didOpen", dict(
            textDocument=dict(**doc, languageId="cpp", version=1, text=text)))
        if wait_symbols:
            await send("textDocument/documentSymbol", dict(textDocument=doc), index)
        await send("textDocument/didChange", dict(
            textDocument=dict(**doc, version=2), contentChanges=[dict(text=text + "// edit\n")]))
        await send("textDocument/didClose", dict(textDocument=doc))
    await send("shutdown", None, 99)
    await send("exit")
    child.stdin.close()
    print(f"pid={child.pid} shutdown acknowledged, exit sent", flush=True)


async def run(exe, root, args):
    if args.single:
        files = [root / "one.cpp"]
        files[0].write_text("int f() { return 1; }\n")
    else:
        files = [root / f"unit{i}.cpp" for i in range(12)]
        for path in files:
            path.write_text('#include "f.h"\nint g() { return f(); }\n')
        (root / "f.h").write_text("inline int f() { return 1; }\n")
        (root / "compile_commands.json").write_text(json.dumps([
            dict(directory=str(root), file=str(p), arguments=["clang++", "-c", str(p)])
            for p in files]))
    log = root / "stderr"
    with log.open("wb") as output:
        child = await asyncio.create_subprocess_exec(
            exe, "-j=2", "--enable-config=false", "--background-index=false",
            "--clang-tidy=false", cwd=root, stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=output)
        try:
            await asyncio.wait_for(exercise(child, root, files, args.wait_symbols), 30)
            try:
                await asyncio.wait_for(child.wait(), args.timeout)
            except asyncio.TimeoutError:
                threads = Path(f"/proc/{child.pid}/task")
                if threads.is_dir():
                    print("Linux threads:", len(list(threads.iterdir())))
                print("Exit log:", b"exiting with status 0" in log.read_bytes())
                print(f"Still running after {args.timeout}s")
                return 1
            print("Exited:", child.returncode)
            return child.returncode
        finally:
            # Only the direct child, using the original subprocess handle.
            if child.returncode is None:
                try:
                    child.kill()
                except ProcessLookupError:
                    pass
                await asyncio.wait_for(child.wait(), 5)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("clangd", nargs="?", default="clangd")
    parser.add_argument("--single", action="store_true", help="one file, no database or header")
    parser.add_argument("--wait-symbols", action="store_true")
    parser.add_argument("--timeout", type=int, choices=range(1, 121), metavar="SECONDS", default=10)
    options = parser.parse_args()
    program = shutil.which(options.clangd)
    if not program:
        parser.error("pass the path to a clangd executable")
    executable = Path(program).resolve()
    subprocess.run([executable, "--version"], check=True, timeout=5)
    with tempfile.TemporaryDirectory() as directory:
        raise SystemExit(asyncio.run(run(executable, Path(directory).resolve(), options)))
