"""Paired Linux CLI checks. Capture full-process wall time and verify every result."""
import argparse
import json
import os
from pathlib import Path
import platform
from statistics import median
import subprocess
import tempfile
import time

ROWS = 32768
PATHS = 16384
RUNS = 7


def fixture(root):
    root.mkdir()
    scopes = {}
    files = set()
    for group in ("a", "b"):
        prefix = "src/" + group
        scopes[group] = {"include": [prefix], "exclude": ["**/generated/**"]}
        folder = root / prefix
        folder.mkdir(parents=True)
        for i in range(128):
            source = folder / f"unit {i}.cpp"
            source.write_bytes(b"int Surface();\n" * 16)
            if group == "a":
                files.add(str(source))
    (root / ".scoper.json").write_text(json.dumps(
        dict(version=1, active="a", enabled=True, scopes=scopes)), encoding="utf-8")
    rows = [dict(directory=str(root), file=f"src/{'abcdefgh'[i % 8]}/unit {i}.cpp",
                 arguments=["clang++", "-DVALUE=" + str(i), "-c", f"unit {i}.cpp"])
            for i in range(ROWS)]
    (root / "compile_commands.json").write_text(json.dumps(rows), encoding="utf-8")
    paths = [f"src/{i % 128}/unit{i}.cpp" for i in range(PATHS)]
    definition = dict(include=[f"src/{i}" for i in range(64)], exclude=["**/generated/**"])
    request = dict(protocol=1, op="scope.match", project_root=str(root),
                   input=dict(snapshot=dict(enabled=True, definition=definition), paths=paths))
    return rows, files, json.dumps(request).encode()


def measure(binary, root, work, fixture_data, candidate):
    rows, files, request = fixture_data
    env = dict(os.environ, XDG_CONFIG_HOME=str(work / "config"), SCOPER_STATE_DIR=str(work / "state"),
               XDG_CACHE_HOME=str(work / "cache"), RIPGREP_CONFIG_PATH="")
    times = {}

    def call(metric, *args, stdin=None):
        start = time.perf_counter()
        data = subprocess.check_output([binary, *args], input=stdin, cwd=root, env=env, timeout=45)
        if metric:
            times[metric] = (time.perf_counter() - start) * 1000
        return data

    matches = json.loads(call("matcher", "api", "--protocol", "1", stdin=request))["result"]["matches"]
    assert matches == [i % 128 < 64 for i in range(PATHS)]
    events = [json.loads(line) for line in call("grep", "grep", "-F", "-e", "Surface", "--jsonl").splitlines()]
    assert events[0]["type"] == "header" and events[-1] == {"type": "summary", "count": 2048}
    assert len(events) == 2050
    assert {(r["path"], r["line"]) for r in events[1:-1]} == {
        (file, line) for file in files for line in range(1, 17)}
    for metric, index in (("cold", 0), ("switch", 1), ("warm", 1)):
        if metric == "switch":
            call(None, "scope", "select", "b", "--json")
        reply = json.loads(call(metric, "database", "prepare", "--json"))["result"]
        if candidate:
            assert reply.get("row_index") == {"cold": "built", "switch": "reused"}.get(metric), reply
        output = Path(reply["directory"]) / "compile_commands.json"
        assert json.loads(output.read_bytes()) == rows[index::8]
    return times


def regression(base, candidate):
    # Ignore startup jitter and individual noisy samples. Require a sustained
    # slowdown on the same runner before failing a pull request.
    before, after = median(base), median(candidate)
    return (after > before * 1.4 and after - before > 10
            and sum(b > a * 1.25 for a, b in zip(base, candidate)) >= 5)


def run(args):
    programs = {"candidate": args.executable.resolve()}
    if args.base:
        programs["base"] = args.base.resolve()
    samples = {name: [] for name in programs}
    with tempfile.TemporaryDirectory(prefix="scoper perf ") as folder:
        temp = Path(folder).resolve()
        root = temp / "project"
        data = fixture(root)
        # Alternate order to share the effects of OS page caching and runner load.
        for i in range(RUNS + 1):
            order = list(programs)
            if i % 2:
                order.reverse()
            for name in order:
                times = measure(programs[name], root, temp / f"{name}{i}", data, name == "candidate")
                if i:
                    samples[name].append(times)
    report = ["## Scoper CLI performance", "",
              "Median milliseconds across seven fresh processes after warmup on Linux.",
              "", "| Workload | Base | Candidate | Change |", "|---|---:|---:|---:|"]
    failures = []
    for metric in ("cold", "switch", "warm", "matcher", "grep"):
        values = [row[metric] for row in samples["candidate"]]
        current = median(values)
        previous = delta = "—"
        if args.base:
            base = [row[metric] for row in samples["base"]]
            previous = f"{median(base):.2f}"
            delta = f"{current / median(base) - 1:+.1%}"
            if regression(base, values):
                failures.append(metric)
        report.append(f"| {metric} | {previous} | {current:.2f} | {delta} |")
    speed = PATHS * 1000 / median(row["matcher"] for row in samples["candidate"])
    report.extend(["", f"Matcher throughput was {speed:,.0f} paths/s including protocol overhead."])
    summary = "\n".join(report) + "\n"
    print(summary)
    if os.getenv("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as dest:
            dest.write(summary)
    if args.output:
        result = dict(revision=os.getenv("GITHUB_SHA"), base=os.getenv("BASE_SHA"),
                      platform=platform.platform(), rows=ROWS, paths=PATHS, samples_ms=samples,
                      regressions=failures)
        args.output.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    if failures:
        raise SystemExit("Sustained slowdown in " + ", ".join(failures))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    parser.add_argument("--base", type=Path)
    parser.add_argument("--output", type=Path)
    options = parser.parse_args()
    if platform.system() != "Linux":
        parser.error("requires Linux for XDG cache isolation")
    run(options)
