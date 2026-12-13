"""Pair fresh headless Neovim runs using the same absolute fixture paths."""
import argparse
import itertools
import json
import math
import os
from pathlib import Path
import statistics
import subprocess
import tempfile


def revision(repo):
    return subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip()


def summary(values):
    return {
        "median": statistics.median(values),
        "p95": sorted(values)[math.ceil(len(values) * 0.95) - 1],
        "min": min(values),
        "max": max(values),
        "n": len(values),
    }


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("baseline", type=Path)
    ap.add_argument("output", type=Path)
    ap.add_argument("--pairs", type=int, default=5)
    ap.add_argument("--sizes", type=int, nargs="+", default=[10000, 100000, 500000])
    backends = ("fzf", "telescope", "native", "windows")
    ap.add_argument("--backends", nargs="+", choices=backends, default=backends)
    ap.add_argument("--command", choices=("find", "grep"))
    ap.add_argument("--density", choices=("sparse", "mostly"))
    args = ap.parse_args()
    if args.pairs < 1 or min(args.sizes) < 500:
        ap.error("use at least one pair and 500 rows to include the first sparse hit")
    dependencies = []
    if "fzf" in args.backends:
        dependencies.append("FZF_LUA")
    if "telescope" in args.backends:
        dependencies.extend(("TELESCOPE", "PLENARY"))
    for key in dependencies:
        if not os.environ.get(key):
            ap.error(f"set {key} to the backend checkout")
    script = Path(__file__).resolve().with_suffix(".lua")
    repos = {"base": args.baseline.resolve(), "head": script.parents[1]}
    data = {
        "revisions": {key: revision(path) for key, path in repos.items()},
        "dependencies": {key: revision(os.environ[key]) for key in dependencies},
        "editor": subprocess.check_output(["nvim", "--version"], text=True).splitlines()[0],
        "cases": {},
    }
    with tempfile.TemporaryDirectory(prefix="scoper-pickers-") as temp:
        root = Path(temp).resolve()
        (root / "project/src/tools").mkdir(parents=True)
        (root / "external/part").mkdir(parents=True)
        (root / "project/link").symlink_to("../external", target_is_directory=True)
        env = dict(os.environ, NVIM_LOG_FILE=str(root / "nvim.log"))
        for name in ("CONFIG", "CACHE", "DATA", "STATE"):
            env["XDG_" + name + "_HOME"] = str(root / name)
        for backend, command, density, size in itertools.product(
            args.backends, ("find", "grep"), ("sparse", "mostly"), args.sizes
        ):
            if args.command and args.command != command:
                continue
            if args.density and args.density != density:
                continue
            if backend == "windows" and command == "grep":
                continue
            key = f"{backend}/{command}/{density}/{size}"
            print(key, flush=True)
            case = data["cases"][key] = {"base": [], "head": []}
            for i in range(args.pairs + 1):
                # Instrumentation inhibits JIT compilation. Count once separately.
                for label in (["base", "head"] if i % 2 == 0 else ["head", "base"]):
                    proc = subprocess.run(
                        ["nvim", "--headless", "-u", "NONE", "-i", "NONE", "-l", script,
                         backend, command, density, str(size), root, "count" if i == 0 else "time"],
                        cwd=repos[label], env=env, stderr=subprocess.STDOUT,
                        stdout=subprocess.PIPE, text=True,
                    )
                    if proc.returncode:
                        raise RuntimeError(proc.stdout)
                    record = json.loads(proc.stdout.strip().splitlines()[-1])
                    if case.setdefault("kept", record["kept"]) != record["kept"]:
                        raise ValueError(f"{key}: different result counts")
                    if i == 0:
                        case[label + "_counts"] = record["counts"]
                    else:
                        case[label].append(record)
            case["summary"] = {}
            for field in ("first_ms", "total_ms", "retained_kib", "post_input_kib"):
                a, b = ([r[field] for r in case[label]] for label in ("base", "head"))
                case["summary"][field] = {
                    "base": summary(a), "head": summary(b),
                    "paired_delta": summary([y - x for x, y in zip(a, b)]),
                }
            args.output.write_text(json.dumps(data, indent=2) + "\n")


if __name__ == "__main__":
    main()
