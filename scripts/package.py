"""Produce and smoke-test one self-contained offline release archive."""
import argparse
import gzip
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tarfile
import tempfile
import zipfile

from build import ROOT, build
from ripgrep import install as install_ripgrep

SOURCE = ("README.md", "LICENSE", "doc", "docs", "licenses", "lua", "plugin", "cli", "adapters/fresh", "scripts/build.py")


def pack(tree, output, windows):
    paths = sorted(p for p in tree.rglob("*") if p.is_file())
    if windows:
        with zipfile.ZipFile(output, "w") as archive:
            for path in paths:
                info = zipfile.ZipInfo(path.relative_to(tree).as_posix())
                info.create_system = 3
                info.external_attr = 0o100644 << 16
                archive.writestr(info, path.read_bytes(), compress_type=zipfile.ZIP_DEFLATED)
    else:
        with output.open("wb") as raw, gzip.GzipFile(filename="", fileobj=raw, mode="wb", mtime=0) as gz:
            with tarfile.open(fileobj=gz, mode="w") as archive:
                for path in paths:
                    name = path.relative_to(tree).as_posix()
                    info = tarfile.TarInfo(name)
                    info.mode = 0o755 if name.startswith(("bin/", "runtime/")) else 0o644
                    info.size = path.stat().st_size
                    with path.open("rb") as fp:
                        archive.addfile(info, fp)


def main(runtime, out):
    windows = os.name == "nt"
    suffix = ".exe" if windows else ""
    out.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as temp:
        base = Path(temp)
        tree = base / "package"
        tree.mkdir()
        for name in SOURCE:
            src, dst = ROOT / name, tree / name
            if src.is_dir():
                shutil.copytree(src, dst)
            else:
                dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(src, dst)
        (tree / "runtime").mkdir()
        shutil.copyfile(runtime, tree / "runtime" / ("luvi" + suffix))
        binary = tree / "bin" / ("scoper" + suffix)
        build(runtime, binary)
        probe = json.loads(subprocess.check_output([binary, "version", "--json"]))["result"]
        version = probe["version"]
        rg_target, digest = install_ripgrep(tree)
        target = "x86_64-unknown-linux-gnu" if platform.system() == "Linux" else rg_target
        (tree / "DEPENDENCIES.json").write_text(json.dumps({
            "version": version, "target": target, "luvi": "2.15.0",
            "luvi_sha256": hashlib.sha256(runtime.read_bytes()).hexdigest(),
            "ripgrep": "15.2.0", "ripgrep_archive_sha256": digest,
            "licenses": "licenses/"
        }, indent=2) + "\n", encoding="utf-8")
        output = out / ("scoper-" + version + "-" + target + (".zip" if windows else ".tar.gz"))
        pack(tree, output, windows)
        install = base / "offline install"
        shutil.unpack_archive(str(output), str(install))
        assert (install / "doc/scoper.txt").is_file()
        installed = install / "bin" / binary.name
        env = dict(os.environ, PATH="", SCOPER_STATE_DIR=str(base / "state"))
        assert json.loads(subprocess.check_output([installed, "version", "--json"], env=env))["ok"]
        root = base / "sample"
        root.mkdir()
        (root / "sample.cpp").touch()
        subprocess.run([install / "bin" / ("rg" + suffix), "--version"], cwd=root, env=env, check=True)
        probe = subprocess.run([installed, "files", "--json"], cwd=root, env=env, capture_output=True)
        if probe.returncode:
            raise RuntimeError(f"offline files exited {probe.returncode}: {probe.stdout!r} {probe.stderr!r}")
        result = json.loads(probe.stdout)
        assert result["result"]["count"] == 1, result
        rebuilt = base / binary.name
        subprocess.run([sys.executable, install / "scripts/build.py", "--luvi",
                        install / "runtime" / ("luvi" + suffix), "--output", rebuilt], env=env, check=True)
        if rebuilt.read_bytes() != installed.read_bytes():
            raise ValueError("offline rebuild differs from packaged executable")
        print(output)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--luvi", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    main(args.luvi.resolve(), args.output.resolve())
