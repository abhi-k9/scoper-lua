"""Build a self-contained Scoper executable with an explicitly supplied Luvi runtime."""
import argparse
from pathlib import Path
import os
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SHARED = ("scope", "path", "windows", "session", "store", "util", "cdb", "database", "preparation", "project_config", "migration", "locations")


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
        shutil.copytree(ROOT / "licenses", stage / "licenses")
        shutil.copyfile(ROOT / "LICENSE", stage / "LICENSE")
        (stage / "scoper").mkdir()
        for module in SHARED:
            filename = module + ".lua"
            shutil.copyfile(ROOT / "lua" / "scoper" / filename, stage / "scoper" / filename)
        executable = Path(tmp) / output.name
        subprocess.run([str(runtime), str(stage), "-o", str(executable)], check=True)
        executable.chmod(0o755)
        os.replace(executable, output)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--luvi", required=True, help="path to a Luvi LuaJIT regular executable")
    parser.add_argument("--output", required=True)
    options = parser.parse_args()
    build(options.luvi, options.output)
