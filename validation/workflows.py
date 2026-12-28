"""Exercise portable commands, the native editor and their shared store."""
import argparse
import base64
import concurrent.futures
import errno
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def exercise_xdg(executable, nvim):
    # Invalid XDG directories must never turn files in the project into
    # personal overrides, even when both hosts start from that directory.
    with tempfile.TemporaryDirectory() as folder:
        home = Path(folder).resolve()
        project = home / "project"
        decoy = project / "relative/scoper/config.json"
        decoy.parent.mkdir(parents=True)
        decoy.write_text("invalid personal config", encoding="utf-8")
        env = dict(os.environ, HOME=str(home), NVIM_APPNAME="scoper-test")
        env.pop("SCOPER_STATE_DIR", None)

        def cli(*args):
            raw = subprocess.check_output([executable, *args, "--json"], cwd=project, env=env, timeout=30)
            return json.loads(raw)["result"]

        script = home / "check.lua"
        script.write_text("""
vim.opt.rtp:prepend(vim.env.SCOPER_CHECKOUT)
local host = require("scoper.host")
assert(host.state_dir() == vim.env.HOME .. "/.local/share/scoper-test/scoper")
assert(host.editor_dir("cache") == vim.env.HOME .. "/.cache/scoper-test/scoper")
assert(host.portable_dir("state") == vim.env.HOME .. "/.local/state/scoper")
local scoper = require("scoper")
scoper.setup({ executable = false })
assert(scoper.snapshot().scope == "shared")
""", encoding="utf-8")
        for value in ("relative", ""):
            for kind in ("DATA", "CONFIG", "CACHE", "STATE"):
                env[f"XDG_{kind}_HOME"] = value
            assert cli("config", "show")["user"] == str(home / ".config/scoper/config.json")
            info = cli("status")
            assert Path(info["state_path"]).parent == home / ".local/share/scoper-test/scoper"
            assert info["cache"] == str(home / ".cache/scoper")
            if value:
                cli("scope", "create", "shared")
            assert cli("status")["scope"] == "shared"
            subprocess.run([nvim, "--headless", "--noplugin", "-u", "NONE", "-i", "NONE", "-l", script],
                           env=dict(env, SCOPER_CHECKOUT=str(ROOT)), cwd=project, check=True, timeout=30)
        assert decoy.read_text(encoding="utf-8") == "invalid personal config"
        assert list(project.rglob("*.json")) == [decoy]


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

        for option in ("--project-root", "--state-dir"):
            assert invoke("status", option, "", expected=2)["code"] == "invalid_input"
        assert invoke("grep", "-e", "--", expected=1)["count"] == 0
        assert invoke("grep", "-e", "--json", "--invalid", machine=False, expected=2) == b""
        def diagnose():
            return invoke("doctor", "--to", str(target))["storage"]

        assert diagnose()["status"] == "empty"
        assert not legacy.exists() and not target.exists()
        assert invoke("scope", "explain", "file.cpp")["reason"] == "disabled"
        assert "--if-version" in invoke("--help")["usage"]
        forbidden = dict(protocol=1, id="help", op="help", project_root=str(project), input={})
        broken = json.dumps(forbidden).replace('"help"', r'"\ud83d\u0061\ude80"', 1)
        assert invoke("api", "--protocol", "1", stdin=broken.encode(),
                      expected=2)["code"] == "invalid_json"
        assert invoke("api", "--protocol", "1", stdin=json.dumps(forbidden).encode(),
                      expected=2)["code"] == "unsupported_operation"
        caps = invoke("version")["capabilities"]
        assert {"scope.explain", "cdb.worker.v1", "cdb.worker.v2"} <= set(caps)
        assert "compile-info" in caps
        assert invoke("compile-info", "missing.h", expected=4)["code"] == "missing_database"
        source = project / "compile_commands.json"
        payload = json.dumps([
            dict(directory=".", file="src/one.cpp", arguments=["clang++", "-Iinc dir", "@private"]),
            dict(directory=str(project), file="src/one.cpp", command="cc -DB=2 -c src/one.cpp"),
        ]).encode()
        source.write_bytes(payload)
        report = invoke("compile-info", "src/one.cpp")
        assert report["count"] == 2 and report["entries"][0]["includes"] == ["inc dir"]
        assert report["entries"][1]["defines"] == ["B=2"]
        assert b"Recorded command 2 of 2" in invoke("compile-info", "src/one.cpp", machine=False)
        request = dict(protocol=1, op="compile-info", project_root=str(project), input={"path": "header.h"})
        assert invoke("api", "--protocol", "1", stdin=json.dumps(request).encode())["count"] == 0
        assert source.read_bytes() == payload
        source.write_bytes(b'[{"command":"private"}]')
        error = invoke("compile-info", "src/one.cpp", expected=4)
        assert error["code"] == "invalid_database" and "private" not in error["message"]
        source.unlink()
        info = invoke("status")
        assert info["scope"] == "default"
        assert invoke("database", "prepare", expected=4)["code"] == "missing_database"
        invoke("database", "select", "missing.json")
        error = invoke("database", "prepare", expected=4)
        assert "missing.json" in error["message"] and "database select" in error["message"]
        invoke("database", "clear")
        fallback = invoke("lsp", "clangd-config", "--fallback")
        assert fallback["disposition"] == "native" and fallback["argv"] == [], fallback
        assert invoke("scope", "create", "render")["persisted"]
        added = invoke("include", "add", "src", "src")
        assert [item["changed"] for item in added["items"]] == [True, False]
        literal = project / "lib[ab]"
        literal.mkdir()
        invoke("include", "add", str(literal))
        invoke("scope", "enable")
        assert invoke("scope", "match", "lib[ab]/a.c", "liba/a.c")["matches"] == [True, False]
        pattern = "lib[ab]/*.c"
        absolute = str(literal / "*.c")
        changes = invoke("include", "add", absolute, pattern, absolute)
        assert changes["count"] == 2
        assert [item["changed"] for item in changes["items"]] == [True, True, False]
        env["SCOPER_WORKFLOW_ROOT"] = str(project)
        removed = invoke("include", "remove", "$SCOPER_WORKFLOW_ROOT/lib[ab]/*.c", absolute)
        assert removed["count"] == 1
        assert [item["changed"] for item in removed["items"]] == [True, False]
        del env["SCOPER_WORKFLOW_ROOT"]
        invoke("include", "remove", str(literal))
        assert invoke("scope", "match", "lib[ab]/a.c", "liba/a.c")["matches"] == [False, True]
        invoke("include", "remove", pattern)
        # Stored paths stay literal when an environment variable is later set.
        variable = "SCOPER_WORKFLOW_LITERAL"
        env.pop(variable, None)
        invoke("include", "add", "$" + variable)
        env[variable] = "src"
        removed = invoke("include", "remove", "src", "src")
        assert [item["changed"] for item in removed["items"]] == [True, False]
        added = invoke("include", "add", "src")
        assert added["count"] == 1 and added["items"][0]["changed"]
        del env[variable]
        invoke("include", "remove", "$" + variable)
        invoke("scope", "enable")
        assert invoke("scope", "toggle", "--if-version", info["version"], expected=3)["code"] == "state_conflict"
        assert invoke("scope", "toggle", expected=2)["code"] == "invalid_input"
        assert invoke("scope", "match", "src/one.cpp", "outside.cpp")["matches"] == [True, False]
        assert b"include src" in invoke("scope", "explain", "src/one.cpp", machine=False)
        why = invoke("scope", "explain", "src/one.cpp")
        assert why["matched"] and why["include"] == "src" and why["reason"] == "included"
        assert invoke("scope", "explain", "other.cpp")["reason"] == "no_include"
        request = dict(protocol=1, project_root=str(project), op="scope.explain", input={
            "path": "src/generated/test.cpp", "snapshot": {"enabled": True, "definition": {
                "include": ["src/**/*.cpp"], "exclude": ["**/generated/**"]}}})
        why = invoke("api", "--protocol", "1", stdin=json.dumps(request).encode())
        assert why["reason"] == "excluded" and why["exclude"] == "**/generated/**"
        assert why["include"] == "src/**/*.cpp" and not why["matched"]
        assert [Path(x["path"]) for x in invoke("files")["records"]] == [src / "one.cpp"]
        lines = invoke("grep", "-F", "-e", "value", "--jsonl", machine=False).splitlines()
        assert [json.loads(x)["type"] for x in lines] == ["header", "match", "summary"]
        # Fast JSONL, aggregate JSON and plain reporting must agree on spans and escaping.
        body = 'λ "hit"\thit\\\n'
        (src / "one.cpp").write_text(body, encoding="utf-8")
        stream = invoke("grep", "-e", "hit", "--jsonl", machine=False).splitlines()
        reply = invoke("grep", "-e", "hit")["records"]
        assert [json.loads(row) for row in stream[1:-1]] == reply
        assert len(reply[0]["spans"]) == 2
        assert reply[0]["column"] == body.encode().index(b"hit") + 1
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
            paths = [entry["path"] for entry in invoke("files")["records"]]
            assert path in paths
            os.unlink(unusual)
            # argv and metadata must also produce decodable envelopes, even
            # on filesystems that reject creating a non-UTF-8 filename.
            error = invoke(b"--invalid-\xff", expected=2)
            assert r"\xff" in error["message"]
            if isinstance(path, dict):
                why = invoke("scope", "explain", unusual)
                assert why["path"] == path
                bad_root = os.fsencode(base) + b"/root-\xff"
                os.mkdir(bad_root)
                status = invoke("--project-root", bad_root, "status")
                assert base64.b64decode(status["root"]["bytes"]) == bad_root
                header = invoke("--project-root", bad_root, "files", "--jsonl", machine=False)
                assert json.loads(header.splitlines()[0])["project_root"] == status["root"]

        # A record can span many pipe reads. Plain output needs its own
        # delimiter when the final source line has none.
        long_line, short_line = src / "long.cpp", src / "short.cpp"
        long_line.write_bytes(b"x" * 524288 + b"needle")
        short_line.write_bytes(b"needle")
        rows = invoke("grep", "-F", "-e", "needle")["records"]
        assert sorted(row["column"] for row in rows) == [1, 524289]
        assert all(row["text"].endswith("needle") for row in rows)
        plain = invoke("grep", "-F", "-e", "needle", machine=False)
        assert len(plain.splitlines()) == 2 and plain.endswith(b"\n")
        long_line.unlink()
        short_line.unlink()

        # Batch overlapping roots while honoring an explicitly selected ignored file.
        (src / ".ignore").write_text("ignored.cpp\n", encoding="utf-8")
        (src / "ignored.cpp").write_text("hit twice: hit\n", encoding="utf-8")
        invoke("include", "add", "src/one.cpp", "src/ignored.cpp")
        found = invoke("files")["records"]
        assert sorted(Path(r["path"]).name for r in found) == ["ignored.cpp", "one.cpp"]
        matches = invoke("grep", "-F", "-e", "hit")["records"]
        assert sorted(Path(r["path"]).name for r in matches) == ["ignored.cpp", "one.cpp"]
        assert all(len(row["spans"]) == 2 for row in matches)
        invoke("include", "remove", "src/one.cpp", "src/ignored.cpp")

        state_path = Path(info["state_path"])
        state = json.loads(state_path.read_bytes())
        state_path.write_bytes(b"{")
        report = invoke("doctor")
        assert report["storage"]["status"] == "invalid_source" and report["load_error"]
        assert state_path.read_bytes() == b"{" and not list(legacy.glob("*.corrupt-*"))
        tracking_id = 123456789012345678901234567890123
        state["extra"] = {"unknown": [], "ids": [tracking_id, -tracking_id, 9007199254740993],
                          "literal": str(tracking_id), "object": {"lexeme": str(tracking_id)}}
        state["scopes"]["render"]["foreign_id"] = tracking_id
        del state["schema_version"]
        state_path.write_text(json.dumps(state), encoding="utf-8")
        before = state_path.read_bytes()
        cmd = ["state", "migrate", "--from", str(legacy), "--to", str(target)]
        assert invoke("scope", "show")["definition"]["foreign_id"] == tracking_id
        assert invoke("scope", "match", "src/one.cpp", "outside.cpp")["matches"] == [True, False]
        assert [Path(path) for path in invoke("scope", "query")["roots"]] == [src]
        request = {"protocol": 1, "project_root": str(project), "op": "scope.query",
                   "input": {"snapshot": {"enabled": True, "definition": state["scopes"]["render"]}}}
        assert invoke("api", "--protocol", "1", stdin=json.dumps(request).encode(),
                      expected=2)["code"] == "invalid_input"
        exported = Path(invoke("config", "export")["path"])
        definition = json.loads(exported.read_bytes())["scopes"]["render"]
        assert definition == {"include": ["src"], "exclude": []}, definition
        exported.unlink()
        assert state_path.read_bytes() == before
        # Two integers can round to the same binary64. A pre-existing divergent
        # target must still be rejected, including when only an extension differs.
        target.mkdir()
        divergent = json.loads(state_path.read_bytes())
        divergent["scopes"]["render"]["foreign_id"] += 1
        target_file = target / state_path.name
        target_file.write_text(json.dumps(divergent), encoding="utf-8")
        assert invoke(*cmd, "--dry-run", expected=3)["code"] == "migration_conflict"
        assert diagnose()["status"] == "divergent"
        assert state_path.read_bytes() == before
        target_file.unlink()
        target.rmdir()
        assert invoke(*cmd, "--dry-run")["dry_run"] and not target.exists()
        migrated = Path(invoke(*cmd)["target"])
        assert json.loads(migrated.read_bytes())["extra"] == state["extra"]
        assert diagnose()["rollback_safe"]
        active_bytes = migrated.read_bytes()
        migrated.unlink()
        report = invoke("doctor")
        assert report["storage"]["status"] == "missing_target" and report["load_error"]
        assert not migrated.exists()
        migrated.write_bytes(active_bytes)
        state_path.write_bytes(before + b" ")
        assert diagnose()["status"] == "source_changed"
        state_path.write_bytes(before)
        marker = Path(str(state_path) + ".migration.json")
        activation = marker.read_bytes()
        marker.write_bytes(b"broken")
        assert diagnose()["status"] == "invalid_marker"
        marker.write_bytes(activation)
        reverse = ["state", "migrate", "--from", str(target), "--to", str(legacy)]
        for args in (["--dry-run"], []):
            assert invoke(*reverse, *args, expected=3)["code"] == "migration_conflict"
        assert not Path(str(migrated) + ".migration.json").exists()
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
local path=s.store().path()
local contents=vim.fn.readfile(path,"b")
assert(vim.uv.fs_unlink(path))
s.context()
assert(s.store().error() and s.active_name()=="render")
assert(not s.save())
assert(not vim.uv.fs_stat(path))
assert(vim.fn.writefile(contents,path,"b")==0)
assert(s.reload({force=true,quiet=true}).persisted)
-- A second activation after opening the editor must invalidate this writer.
local dir=vim.fs.dirname(path)
local function migrate(opt)
  local cmd={vim.env.SCOPER_EXECUTABLE,"--project-root",arg[2],"state","migrate",
             "--from",dir,"--to",dir.."-next",opt}
  local result=vim.system(cmd):wait()
  assert(result.code==0,result.stderr)
end
migrate()
local saved,outcome=s.save()
assert(not saved and outcome.reason=="conflict")
migrate("--rollback")
assert(s.reload({force=true,quiet=true}).persisted)
assert(s.add_excludes({"**/generated/**"})==1)
assert(s.last_result().persisted)
""", encoding="utf-8")
        subprocess.run([nvim, "--headless", "-i", "NONE", "-u", "NONE", "-l", lua, ROOT, project],
                       check=True, env=env, timeout=15, cwd=project)
        assert invoke("exclude", "list")["paths"] == ["**/generated/**"]
        def check_extensions():
            saved = json.loads(migrated.read_bytes())
            assert saved["extra"] == state["extra"]
            assert saved["scopes"]["render"]["foreign_id"] == tracking_id
        report = diagnose()
        assert report["status"] == "active_edited" and report["healthy"] and not report["rollback_safe"]
        check_extensions()  # Neovim publication after migration
        assert invoke(*cmd, "--rollback", expected=3)["code"] == "migration_conflict"
        assert state_path.read_bytes() == before

        version = invoke("status")["version"]
        def writer(i):
            cmd = [executable, "include", "add", "generated" + str(i), "--if-version", version, "--json"]
            return subprocess.run(cmd, env=env, cwd=project, capture_output=True, timeout=15).returncode
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
            codes = list(pool.map(writer, range(4)))
        assert sorted(codes) == [0, 3, 3, 3], codes
        names = ["generated" + str(i) for i in range(4)]
        saved = json.loads(migrated.read_bytes())
        includes = saved["scopes"][saved["active"]]["include"]
        winners = [code == 0 for code in codes]
        assert [name in includes for name in names] == winners, includes
        assert invoke("scope", "match", *(name + "/x.cpp" for name in names))["matches"] == winners
        check_extensions()  # CLI publication after the editor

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

        # Cross a reader chunk in a standard row and send a Unicode escape
        # through the general parser. Check canonical bytes and decoded contents.
        standard = {"output": "ø.o", "file": "src/one.cpp", "directory": str(project),
                    "arguments": ["cc", 'a"b', "x" * 270000], "command": "cc\t@flags"}
        selected.write_text(json.dumps([standard], ensure_ascii=False), encoding="utf-8")
        output = Path(invoke("database", "prepare")["directory"]) / "compile_commands.json"
        # A new scope definition over the same source should reuse only
        # validated offsets. Its canonical output must match the full scan.
        invoke("exclude", "add", "unrelated")
        indexed = invoke("database", "prepare")
        assert indexed["row_index"] == "reused", indexed
        reused = Path(indexed["directory"]) / "compile_commands.json"
        assert reused.read_bytes() == output.read_bytes()
        canonical = json.dumps([standard], ensure_ascii=False, sort_keys=True, separators=(",", ":"))
        assert output.read_bytes() == canonical.encode() + b"\n"
        escaped = json.dumps([standard], ensure_ascii=True)
        selected.write_bytes(escaped.encode())
        output = Path(invoke("database", "prepare")["directory"]) / "compile_commands.json"
        assert json.loads(output.read_bytes()) == [standard]
        # Even an excluded malformed row must fail validation.
        invalid = dict(standard, file="outside.cpp", arguments=[12])
        # Both command representations must be valid when both are present.
        selected.write_text(json.dumps([standard, invalid]), encoding="utf-8")
        invoke("database", "prepare", expected=4)
        invoke("include", "clear")
        invoke("include", "add", "only-missing")
        assert invoke("files")["count"] == 0
        print("Verified CLI/editor persistence, concurrent writers, migration, search and CDB publication")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    parser.add_argument("--nvim", default="nvim")
    args = parser.parse_args()
    if sys.platform.startswith("linux"):
        exercise_xdg(args.executable.resolve(), args.nvim)
    exercise(args.executable.resolve(), args.nvim)
