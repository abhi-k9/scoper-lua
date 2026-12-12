"""Build a self-contained Scoper executable with an explicitly supplied Luvi runtime."""
import argparse
from pathlib import Path
import os
import shutil
import zipfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SHARED = ("scope", "path", "windows", "session", "store", "util", "cdb", "database", "preparation", "project_config", "migration", "locations", "records", "row_index", "lock", "vendor/decoder", "json_codec", "json_tokens", "state_json")


def build(runtime, output):
    runtime = Path(runtime).resolve(strict=True)
    output = Path(output).resolve()
    if runtime == output:
        raise ValueError("output must differ from the Luvi runtime")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as tmp:
        stage = Path(tmp) / "bundle"
        shutil.copytree(ROOT / "cli", stage / "cli")
        (stage / "cli" / "main.lua").rename(stage / "main.lua")
        shutil.copytree(ROOT / "licenses", stage / "licenses", ignore=shutil.ignore_patterns("ripgrep"))
        shutil.copyfile(ROOT / "LICENSE", stage / "LICENSE")
        (stage / "scoper").mkdir()
        for module in SHARED:
            filename = module + ".lua"
            dest = stage / "scoper" / filename
            dest.parent.mkdir(exist_ok=True)
            shutil.copyfile(ROOT / "lua" / "scoper" / filename, dest)
        executable = Path(tmp) / output.name
        # Luvi loads the ZIP appended to its executable. Fixed headers, sorted
        # paths and stored entries make builds independent of checkout times,
        # platform umasks and the host compression library version.
        shutil.copyfile(runtime, executable)
        with zipfile.ZipFile(executable, "a") as bundle:
            for source in sorted(path for path in stage.rglob("*") if path.is_file()):
                entry = zipfile.ZipInfo(source.relative_to(stage).as_posix())
                entry.create_system = 3
                entry.external_attr = 0o100644 << 16
                bundle.writestr(entry, source.read_bytes())
        executable.chmod(0o755)
        os.replace(executable, output)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--luvi", required=True, help="path to a Luvi LuaJIT regular executable")
    parser.add_argument("--output", required=True)
    options = parser.parse_args()
    build(options.luvi, options.output)
