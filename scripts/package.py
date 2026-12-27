"""Produce and smoke-test one self-contained offline release archive."""
import argparse
import gzip
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import zipfile

from build import BUNDLE, build, source
from dependencies import LUVI, LUVI_VERSION, host, verify
from ripgrep import VERSION as RIPGREP_VERSION, install as install_ripgrep

EDITOR = (
    "cdb_worker", "clangd", "companion", "host", "init", "inspection_client", "inspection_view", "inspector", "worker", "lsp", "mason", "panel",
    "pickers", "pipeline", "platform", "state", "ui",
)
GUIDES = (
    "architecture", "cdb-performance", "clangd-shutdown", "interface", "neovim",
    "scale", "validation",
)
SOURCE = (
    *BUNDLE, "README.md", "doc/scoper.txt", "plugin/scoper.lua",
    "adapters/fresh/scoper.ts", "scripts/build.py",
    *(f"lua/scoper/{module}.lua" for module in EDITOR),
    *(f"docs/{name}.md" for name in GUIDES),
)


def copy_sources(tree):
    for name in SOURCE:
        dst = tree / name
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source(name), dst)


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
    # The archive becomes visible only after the installed bits pass the
    # smoke test. Stage on the destination volume so replacement is atomic.
    with tempfile.TemporaryDirectory(dir=out) as temp:
        base = Path(temp)
        tree = base / "package"
        tree.mkdir()
        copy_sources(tree)
        (tree / "runtime").mkdir()
        # Run and ship the same checked bytes, even if the input is replaced.
        _, luvi_digest = LUVI[host()]
        staged_runtime = tree / "runtime" / ("luvi" + suffix)
        staged_runtime.write_bytes(verify(runtime.read_bytes(), luvi_digest))
        binary = tree / "bin" / ("scoper" + suffix)
        build(staged_runtime, binary)
        probe = json.loads(subprocess.check_output([binary, "version", "--json"]))["result"]
        version = probe["version"]
        rg_target, digest = install_ripgrep(tree)
        target = "x86_64-unknown-linux-gnu" if host()[0] == "Linux" else rg_target
        (tree / "DEPENDENCIES.json").write_text(json.dumps({
            "version": version, "target": target, "luvi": LUVI_VERSION,
            "luvi_sha256": luvi_digest,
            "ripgrep": RIPGREP_VERSION, "ripgrep_archive_sha256": digest,
            "licenses": "licenses/"
        }, indent=2) + "\n", encoding="utf-8")
        output = base / ("scoper-" + version + "-" + target + (".zip" if windows else ".tar.gz"))
        pack(tree, output, windows)
        install = base / "offline install"
        shutil.unpack_archive(str(output), str(install))
        if not (install / "doc/scoper.txt").is_file():
            raise ValueError("offline archive is missing the help file")
        installed = install / "bin" / binary.name
        env = dict(os.environ, PATH="", SCOPER_STATE_DIR=str(base / "state"))
        if not json.loads(subprocess.check_output([installed, "version", "--json"], env=env))["ok"]:
            raise ValueError("offline version check failed")
        root = base / "sample"
        root.mkdir()
        (root / "sample.cpp").touch()
        subprocess.run([install / "bin" / ("rg" + suffix), "--version"], cwd=root, env=env, check=True)
        probe = subprocess.run([installed, "files", "--json"], cwd=root, env=env, capture_output=True)
        if probe.returncode:
            raise RuntimeError(f"offline files exited {probe.returncode}: {probe.stdout!r} {probe.stderr!r}")
        result = json.loads(probe.stdout)
        if result["result"]["count"] != 1:
            raise ValueError(f"unexpected offline search result: {result}")
        rebuilt = base / binary.name
        subprocess.run([sys.executable, install / "scripts/build.py", "--luvi",
                        install / "runtime" / ("luvi" + suffix), "--output", rebuilt], env=env, check=True)
        if rebuilt.read_bytes() != installed.read_bytes():
            raise ValueError("offline rebuild differs from packaged executable")
        destination = out / output.name
        os.replace(output, destination)
        print(destination)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--luvi", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    main(args.luvi.resolve(), args.output.resolve())
