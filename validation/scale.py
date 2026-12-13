"""Paired end-to-end editor benchmark. Use Linux for peak RSS (KiB)."""
import argparse
import json
import os
from pathlib import Path
import statistics
import subprocess
import tempfile


def fixture(root, count):
    for i in range(1000):
        ((root if i % 2 == 0 else root.parent) /
         ("src" if i % 2 == 0 else "generated") / str(i)).mkdir(parents=True)
    (root / "build").mkdir()
    with (root / "build/compile_commands.json").open("w", encoding="utf-8") as out:
        out.write("[")
        for i in range(count):
            bucket = i % 1000
            source = "src" if i % 2 == 0 else "../generated"
            file = f"{source}/{bucket}/u{i % 50000}.cpp"
            argv = ["c++", f"-DID={i}", "-c", file]
            row = {"directory": str(root), "file": file, "output": f"{i}.o"}
            if i % 4 < 2:
                row["arguments"] = argv
            else:
                row["command"] = " ".join(argv)
            if i:
                out.write(",")
            json.dump(row, out)
        out.write("]")


def sample(plugin, root, count):
    with tempfile.TemporaryDirectory() as tmp:
        env = dict(os.environ)
        for name in ("DATA", "CACHE", "CONFIG", "STATE"):
            env[f"XDG_{name}_HOME"] = str(Path(tmp) / name)
        for name in ("SCOPER_STATE_DIR", "SCOPER_EXECUTABLE", "NVIM_APPNAME"):
            env.pop(name, None)
        raw = subprocess.check_output([
            "nvim", "--headless", "--noplugin", "-u", "NONE", "-i", "NONE",
            "-l", str(Path(__file__).with_suffix(".lua")), str(plugin), str(root), str(count)
        ], env=env)
        result = json.loads(raw)
        for op, start in [("cold", 0), ("warm", 0), ("switch", 100)]:
            rows = json.loads(Path(result.pop(op + "_path")).read_bytes())
            assert [row["output"] for row in rows] == [
                f"{i}.o" for i in range(count) if start <= i % 1000 < start + 100]
        return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("base", type=Path)
    parser.add_argument("--pairs", type=int, default=5)
    args = parser.parse_args()
    for count in (1000, 10000, 100000):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "repo"
            fixture(root, count)
            plugins = {"base": args.base.resolve(), "head": Path(__file__).resolve().parents[1]}
            samples = {label: [] for label in plugins}
            for i in range(args.pairs):
                for label in (reversed(plugins) if i % 2 else plugins):
                    samples[label].append(sample(plugins[label], root, count))
            for label, results in samples.items():
                print(count, label, {key: round(statistics.median(r[key] for r in results), 3)
                                    if isinstance(value, (int, float)) else value
                                    for key, value in results[0].items()}, flush=True)


if __name__ == "__main__":
    main()
