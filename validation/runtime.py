"""Fetch the pinned Luvi test runtime into an explicit staging path."""
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from dependencies import LUVI, LUVI_VERSION, fetch, host, publish


if __name__ == "__main__":
    target, digest = LUVI[host()]
    suffix = ".exe" if sys.platform == "win32" else ""
    name = f"luvi-{target}-luajit-regular{suffix}"
    url = f"https://github.com/luvit/luvi/releases/download/v{LUVI_VERSION}/{name}"
    path = Path(sys.argv[1])
    publish(path.parent, path.name, fetch(url, digest), executable=True)
