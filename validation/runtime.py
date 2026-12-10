"""Fetch the pinned Luvi test runtime into an explicit CI staging path."""
import hashlib
from pathlib import Path
import platform
import sys
from urllib.request import urlopen

ASSETS = {
    ("Linux", "x86_64"): ("Linux-x86_64", "609b3de65b84b4d21878b7324ec57d9119f7f1d1df56505ec043ce6790a9930f"),
    ("Darwin", "arm64"): ("Darwin-arm64", "40d9508a12287332ee310221cb62147b71a5828196170513dda50abefeb7af88"),
    ("Darwin", "x86_64"): ("Darwin-x86_64", "9bb24bd3977bcc1097ac8be0ef924b11a5614befb854788b6e71a724633d71c3"),
    ("Windows", "amd64"): ("Windows-amd64", "16dfcc5265c144ad1339ba25f1f5e37f8d178ecf27a3f9fa6f5b72b165448dcd"),
}

if __name__ == "__main__":
    system = platform.system()
    target, digest = ASSETS[system, platform.machine().lower()]
    name = "luvi-" + target + "-luajit-regular" + (".exe" if system == "Windows" else "")
    with urlopen("https://github.com/luvit/luvi/releases/download/v2.15.0/" + name, timeout=60) as response:
        binary = response.read()
    if hashlib.sha256(binary).hexdigest() != digest:
        raise ValueError("Luvi distribution checksum mismatch")
    path = Path(sys.argv[1])
    path.write_bytes(binary)
    path.chmod(0o755)
