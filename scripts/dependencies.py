"""Version pins, checksum validation and installation for native build inputs."""
import hashlib
import os
from pathlib import Path
import platform
import tempfile
from urllib.request import urlopen

LUVI_VERSION = "2.15.0"
LUVI = {
    ("Linux", "x86_64"): ("Linux-x86_64", "609b3de65b84b4d21878b7324ec57d9119f7f1d1df56505ec043ce6790a9930f"),
    ("Darwin", "arm64"): ("Darwin-arm64", "40d9508a12287332ee310221cb62147b71a5828196170513dda50abefeb7af88"),
    ("Darwin", "x86_64"): ("Darwin-x86_64", "9bb24bd3977bcc1097ac8be0ef924b11a5614befb854788b6e71a724633d71c3"),
    ("Windows", "amd64"): ("Windows-amd64", "16dfcc5265c144ad1339ba25f1f5e37f8d178ecf27a3f9fa6f5b72b165448dcd"),
}


def host():
    return platform.system(), platform.machine().lower()


def verify(data, expected):
    if hashlib.sha256(data).hexdigest() != expected:
        raise ValueError("distribution checksum mismatch")
    return data


def fetch(url, digest):
    with urlopen(url, timeout=90) as response:
        return verify(response.read(), digest)


def publish(directory, relative, data, *, executable=False):
    # The caller chooses a trusted install directory. Do not follow links
    # below it or truncate an existing hard link to an unrelated file.
    target = Path(directory).resolve() / relative
    if target.resolve() != target or (target.exists() and not target.is_file()):
        raise ValueError(f"expected a regular destination without links: {target}")
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=target.parent) as stage:
        staged = Path(stage) / target.name
        staged.write_bytes(data)
        if executable:
            staged.chmod(0o755)
        os.replace(staged, target)
