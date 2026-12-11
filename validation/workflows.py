"""Exercise portable commands, the native editor and their shared store."""
import argparse
import base64
import concurrent.futures
import errno
import json
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def exercise(executable, nvim):
    with tempfile.TemporaryDirectory(prefix="scoper portable ") as folder:
        base = Path(folder).resolve()
        project = base / "project with spaces"
        src = project / "src"
        src.mkdir(parents=True)
        legacy, target = base / "legacy", base / "portable"
        env = dict(os.environ, SCOPER_STATE_DIR=str(legacy), SCOPER_EXECUTABLE=str(executable))
        for kind in ("CACHE", "STATE", "CONFIG", "DATA"):
            env["XDG_" + kind + "_HOME"] = str(base / kind.lower())
        (src / "one.cpp").write_text("int value;\n", encoding="utf-8")
        (project / "outside.cpp").write_text("int other;\n", encoding="utf-8")

        def invoke(*args, expected=0, stdin=None, machine=True):
            cmd = [executable, *args]
            if machine and args[0] != "api":
                cmd += ["--json"]
            result = subprocess.run(cmd, input=stdin, capture_output=True, cwd=project,
                                    env=env, timeout=15)
            assert result.returncode == expected, (cmd, result.returncode, result.stdout, result.stderr)
            if not machine:
                return result.stdout
            response = json.loads(result.stdout)
            assert response["ok"] == (expected in (0, 1)), response
            return response.get("result", response.get("error"))

        info = invoke("status")
        assert info["scope"] == "default"
        assert invoke("database", "prepare", expected=4)["code"] == "missing_database"
        fallback = invoke("lsp", "clangd-config", "--fallback")
        assert fallback["disposition"] == "native" and fallback["argv"] == [], fallback
        assert invoke("scope", "create", "render")["persisted"]
        added = invoke("include", "add", "src", "src")
        assert [item["changed"] for item in added["items"]] == [True, False]
        invoke("scope", "enable")
        assert invoke("scope", "toggle", "--if-version", info["version"], expected=3)["code"] == "state_conflict"
        assert invoke("scope", "toggle", expected=2)["code"] == "invalid_input"
        assert invoke("scope", "match", "src/one.cpp", "outside.cpp")["matches"] == [True, False]
        assert [Path(x["path"]) for x in invoke("files")["records"]] == [src / "one.cpp"]
        lines = invoke("grep", "-F", "-e", "value", "--jsonl", machine=False).splitlines()
        assert [json.loads(x)["type"] for x in lines] == ["header", "match", "summary"]
        assert invoke("grep", "-e", "notpresent", expected=1)["count"] == 0
        assert invoke("files", "--null", machine=False).endswith(b"one.cpp\0")
        if os.name != "nt":
            unusual = os.fsencode(src) + b"/bad-\xff\n.cpp"
            try:
                with open(unusual, "wb") as out:
                    out.write(b"magic\n")
            except OSError as error:
                if error.errno != errno.EILSEQ:
                    raise
                # APFS requires valid Unicode. Newlines still exercise record framing.
                unusual = os.fsencode(src) + b"/line\nbreak.cpp"
                with open(unusual, "wb") as out:
                    out.write(b"magic\n")
            assert unusual in invoke("files", "--null", machine=False).split(b"\0")
            path = invoke("grep", "-e", "magic")["records"][0]["path"]
            decoded = os.fsencode(path) if isinstance(path, str) else base64.b64decode(path["bytes"])
            assert decoded == unusual
            os.unlink(unusual)

        state_path = Path(info["state_path"])
        state = json.loads(state_path.read_bytes())
        state["extra"] = {"unknown": []}
        del state["schema_version"]
        state_path.write_text(json.dumps(state), encoding="utf-8")
        before = state_path.read_bytes()
        cmd = ["state", "migrate", "--from", str(legacy), "--to", str(target)]
        assert invoke(*cmd, "--dry-run")["dry_run"] and not target.exists()
        migrated = Path(invoke(*cmd)["target"])
        assert json.loads(migrated.read_bytes())["extra"] == state["extra"]
        assert invoke(*cmd)["action"] == "already_active"
        assert invoke(*cmd, "--rollback")["action"] == "rollback"
        assert state_path.read_bytes() == before
        invoke(*cmd)

        lua = base / "editor.lua"
        lua.write_text("""
vim.opt.runtimepath:prepend(arg[1])
require("scoper").setup({project={root=arg[2]}})
local s=require("scoper.state")
assert(s.active_name()=="render" and s.is_enabled())
assert(s.add_excludes({"**/generated/**"})==1)
assert(s.last_result().persisted)
""", encoding="utf-8")
        subprocess.run([nvim, "--headless", "-i", "NONE", "-u", "NONE", "-l", lua, ROOT, project],
                       check=True, env=env, timeout=15, cwd=project)
        assert invoke("exclude", "list")["paths"] == ["**/generated/**"]
        assert invoke(*cmd, "--rollback", expected=3)["code"] == "migration_conflict"
        assert state_path.read_bytes() == before

        version = invoke("status")["version"]
        def writer(i):
            cmd = [executable, "include", "add", "generated" + str(i), "--if-version", version, "--json"]
            return subprocess.run(cmd, env=env, cwd=project, capture_output=True, timeout=15).returncode
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
            codes = list(pool.map(writer, range(4)))
        assert sorted(codes) == [0, 3, 3, 3], codes

        selected = project / "commands with spaces.json"
        rows = [{"directory": str(project), "file": path, "arguments": ["cc", "-DNAME=A B", "-c", path]}
                for path in ["src/one.cpp", "src/one.cpp", "outside.cpp"]]
        rows[0]["tool_metadata"] = {"id": 999999999999999999999, "other": [True, None]}
        selected.write_text(json.dumps(rows), encoding="utf-8")
        original = selected.read_bytes()
        invoke("database", "select", str(selected))
        def prepare(_):
            result = invoke("database", "prepare")
            output = Path(result["directory"]) / "compile_commands.json"
            assert json.loads(output.read_bytes()) == rows[:2]
            return output
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
            assert len(set(pool.map(prepare, range(8)))) == 1
        assert selected.read_bytes() == original
        invoke("include", "clear")
        invoke("include", "add", "only-missing")
        assert invoke("files")["count"] == 0
        print("Verified CLI/editor persistence, concurrent writers, migration, search and CDB publication")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    parser.add_argument("--nvim", default="nvim")
    args = parser.parse_args()
    exercise(args.executable.resolve(), args.nvim)
