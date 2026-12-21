"""Build a Scoper executable from a checkout or an unpacked offline release."""
import argparse
import os
from pathlib import Path
import shutil
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]

# An offline rebuild has no Git index. Keep the exact inputs here so local
# plugins, editor backups and credentials never travel in the appended ZIP.
SHARED = (
    "cdb", "compiler", "database", "inspection", "inspection_text", "json_codec", "json_tokens", "locations", "lock",
    "migration", "path", "preparation", "project_config", "records", "row_index",
    "scope", "session", "state_json", "store", "util", "vendor/decoder", "windows",
)
CLI = (
    "arguments", "command", "completion", "host", "json", "main", "normalize",
    "platform", "project", "protocol", "rg_json", "search", "vendor/encoder", "vendor/glob",
)
RUNTIME_NOTICES = (
    "libuv", "lpeg", "lua-compat-5.3", "lua-openssl", "lua-zlib", "luajit",
    "luv", "luvi", "miniz", "openssl", "pcre2", "rex", "zlib",
)
BUNDLE = (
    "LICENSE", "licenses/Lunajson.txt", "licenses/Neovim.txt",
    *(f"licenses/runtime/{name}.txt" for name in RUNTIME_NOTICES),
    *(f"lua/scoper/{module}.lua" for module in SHARED),
    *(f"cli/{module}.lua" for module in CLI),
)


def source(name):
    path = ROOT / name
    # Check intermediate directories too. A linked directory could import
    # files outside the checkout even when the leaf is a regular file.
    if path.resolve(strict=True) != path or not path.is_file():
        raise ValueError(f"expected a regular source file without links: {name}")
    return path


def bundle_path(name):
    if name == "cli/main.lua":
        return "main.lua"
    return name.removeprefix("lua/")


def build(runtime, output):
    runtime = Path(runtime).resolve(strict=True)
    output = Path(output)
    if output.is_symlink() or output.resolve() == runtime:
        raise ValueError("output must be a regular path distinct from the Luvi runtime")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as tmp:
        executable = Path(tmp) / output.name
        # Luvi reads a ZIP appended to its executable. Stable entry order,
        # timestamps and permissions make offline rebuilds byte-identical.
        shutil.copyfile(runtime, executable)
        with zipfile.ZipFile(executable, "a") as bundle:
            for name in sorted(BUNDLE, key=bundle_path):
                entry = zipfile.ZipInfo(bundle_path(name))
                entry.create_system = 3
                entry.external_attr = 0o100644 << 16
                bundle.writestr(entry, source(name).read_bytes())
        executable.chmod(0o755)
        os.replace(executable, output)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--luvi", required=True, help="path to a Luvi LuaJIT regular executable")
    parser.add_argument("--output", required=True)
    options = parser.parse_args()
    build(options.luvi, options.output)
