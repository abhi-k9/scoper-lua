"""Bench the real Neovim pipeline, both worker hosts and clangd on Linux."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
RETAIN = (1, 25, 75, 100)


def digest(path):
    h = hashlib.sha256()
    with path.open('rb') as src:
        for block in iter(lambda: src.read(1024 * 1024), b''):
            h.update(block)
    return h.hexdigest()


def fixture(project, rows):
    for tree in ("source tree", "../external src"):
        for n in RETAIN:
            (project / tree / f"p{n}").mkdir(parents=True, exist_ok=True)
    (project / "source tree/p1/unit 0.cpp").write_text(
        "#ifdef FROM_DATABASE\n#error SCOPER_READY\n#endif\n", encoding="utf-8")
    builds = [project / name for name in ("build debug", "build release")]
    for directory in builds:
        directory.mkdir(exist_ok=True)
    db = builds[0] / "compile_commands.json"
    expected = {n: hashlib.sha256(b"[") for n in RETAIN}
    with db.open("wb") as stream:
        stream.write(b"[")
        for unit in range(rows // 2):
            group = next(n for n in RETAIN if unit % 100 < n)
            tree = "../../external src" if unit % 3 == 1 else "../source tree"
            file = f"{tree}/p{group}/unit {unit}.cpp"
            # Two commands for each source, compiled from different directories.
            for index, directory in enumerate(builds):
                row = dict(file=file, directory=str(directory), output=f"{unit}-{index}.o")
                if index:
                    row["command"] = f'clang++ -DFROM_DATABASE -O2 -c "{file}"'
                else:
                    row["arguments"] = ["clang++", "-DFROM_DATABASE", "-g", "-c", file]
                prefix = b"," if unit or index else b""
                stream.write(prefix + json.dumps(row).encode())
                canonical = prefix + json.dumps(row, sort_keys=True, separators=(",", ":")).encode()
                for n, h in expected.items():
                    if group <= n:
                        h.update(canonical)
        stream.write(b"]\n")
    for h in expected.values():
        h.update(b"]\n")
    return db, {n: h.hexdigest() for n, h in expected.items()}


def stage(repo, dest, runtime):
    # Instrument only disposable copies. The CLI and headless worker must use
    # identical probes. Fail loudly if the source anchors stop matching.
    for folder in ("lua", "cli", "licenses", "scripts"):
        shutil.copytree(repo / folder, dest / folder)
    shutil.copy(repo / "LICENSE", dest)

    def insert(file, before, after):
        path = dest / "lua/scoper" / file
        source = path.read_text(encoding="utf-8")
        assert source.count(before) == 1, before
        path.write_text(source.replace(before, after), encoding="utf-8")

    insert("cdb.lua", "function M.run(job)", """function M.run(job)
  local function now() return Host.uv.hrtime() / 1e6 end
  local profile = { worker_start = now(), serialization_ms = 0, probes = 0 }
  Host.profile = profile
  local stat = Host.uv.fs_stat
  Host.uv.fs_stat = function(...)
    profile.probes = profile.probes + 1
    return stat(...)
  end""")
    insert("cdb.lua", "local digest = Host.sha256(encoded)", """local stamp = now()
  profile.filter_ms = stamp - profile.worker_start - profile.serialization_ms
  local digest = Host.sha256(encoded)
  profile.hash_ms = now() - stamp
  local publication = now()""")
    insert("cdb.lua", "    row_index = index,", """    row_index = index,
    profile = (function()
      profile.publication_ms = now() - publication
      profile.rss_kib = Host.uv.getrusage().maxrss
      return profile
    end)(),""")
    insert("records.lua", "if not classify or classify(entry) then", """if not classify or classify(entry) then
          local tick = Host.uv.hrtime()""")
    insert("records.lua", "        end\n        pos = limit", """          Host.profile.serialization_ms = Host.profile.serialization_ms + (Host.uv.hrtime() - tick) / 1e6
        end
        pos = limit""")
    # Include both the old final table.concat and the new buffer conversion.
    # Start after the trailing-byte check, before either reader finishes.
    marker = '    assert(nonspace() == "", "unexpected bytes after compilation database")'
    insert("records.lua", marker, marker + "\n    local finish_start = Host.uv.hrtime()")
    path = dest / "lua/scoper/records.lua"
    line, = (s for s in path.read_text(encoding="utf-8").splitlines()
             if s.startswith("    return ") and s.endswith(", total"))
    insert("records.lua", line, "    local result, retained, rows = " + line.strip()[7:] + """
    local elapsed = (Host.uv.hrtime() - finish_start) / 1e6
    Host.profile.serialization_ms = Host.profile.serialization_ms + elapsed
    return result, retained, rows""")
    if runtime:
        subprocess.run([sys.executable, dest / "scripts/build.py", "--luvi", runtime,
                        "--output", dest / "worker"], check=True)


def trial(plugin, project, size, percent, host, clangd, checksum):
    with tempfile.TemporaryDirectory() as scratch:
        env = dict(os.environ)
        for name in ("CACHE", "CONFIG", "DATA", "STATE"):
            env[f"XDG_{name}_HOME"] = str(Path(scratch) / name)
        for name in ("SCOPER_STATE_DIR", "SCOPER_EXECUTABLE", "NVIM_APPNAME"):
            env.pop(name, None)
        env["NVIM_LOG_FILE"] = str(Path(scratch) / "nvim.log")
        worker = "headless" if host == "headless" else str(plugin / "worker")
        cmd = ["nvim", "--headless", "--noplugin", "-u", "NONE", "-i", "NONE",
               "-l", str(Path(__file__).with_suffix(".lua").resolve()), str(plugin),
               str(project), str(percent), worker]
        if clangd:
            cmd.append(clangd)
        data = json.loads(subprocess.check_output(cmd, env=env, cwd=scratch, timeout=240))
        assert data["total"] == size and data["kept"] == size * percent // 100
        assert digest(Path(data.pop("path"))) == checksum
        return {k: round(v, 3) if isinstance(v, float) else v for k, v in sorted(data.items())}


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("output", type=Path)
    ap.add_argument("--base", type=Path)
    ap.add_argument("--luvi", type=Path, help="also build and measure the companion")
    ap.add_argument("--sizes", type=int, nargs="+", default=[10000, 100000, 500000])
    ap.add_argument("--pairs", type=int, default=1)
    ap.add_argument("--clangd", type=Path, help="also wait for a database-dependent diagnostic")
    args = ap.parse_args()
    if args.pairs < 1 or any(size <= 0 or size % 200 for size in args.sizes):
        ap.error("use a positive pair count and sizes divisible by 200")
    if args.clangd and not args.clangd.is_absolute():
        ap.error("pass the absolute path of a trusted clangd")
    repos = {"base": args.base.resolve()} if args.base else {}
    repos["head"] = ROOT
    versions = {name: subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo,
                                             text=True).strip() for name, repo in repos.items()}
    data = dict(revisions=versions, platform=platform.platform(), fixtures={}, samples=[])
    if hasattr(os, "sched_getaffinity"):
        data["cpus"] = sorted(os.sched_getaffinity(0))
    for name, program in (("nvim", "nvim"), ("clangd", args.clangd)):
        if program:
            data[name] = subprocess.check_output([program, "--version"], text=True).splitlines()[0]
    if args.luvi:
        data["luvi_sha256"] = digest(args.luvi)

    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        for name, repo in repos.items():
            stage(repo, base / name, args.luvi and args.luvi.resolve())
        for size in args.sizes:
            project = base / "project workspace"
            db, checksums = fixture(project, size)
            source = digest(db)
            data["fixtures"][size] = dict(bytes=db.stat().st_size, sha256=source,
                                          output_sha256=checksums)
            for run in range(args.pairs):
                for percent in RETAIN:
                    for host in (["headless", "companion"] if args.luvi else ["headless"]):
                        order = list(repos)
                        if (run + RETAIN.index(percent) + (host == "companion")) % 2:
                            order.reverse()
                        for name in order:
                            sample = trial(base / name, project, size, percent, host,
                                           args.clangd and str(args.clangd.resolve()), checksums[percent])
                            assert digest(db) == source
                            sample.update(implementation=name, host=host, percent=percent, run=run)
                            print(size, percent, host, name, sample["cold_ms"], sample["rss_kib"], flush=True)
                            data["samples"].append(sample)
                            args.output.write_text(json.dumps(data, indent=2) + "\n")


if __name__ == "__main__":
    main()
