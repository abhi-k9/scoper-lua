"""Install the pinned native ripgrep distribution and its license files."""
import io
from pathlib import Path
import os
import sys
import tarfile
import zipfile

from dependencies import fetch, host, publish

VERSION = "15.2.0"
RIPGREP = {
    ("Linux", "x86_64"): ("x86_64-unknown-linux-musl", "33e15bcf1624b25cdd2a55813a47a2f95dbe126268203e76aa6a585d1e7b149c"),
    ("Darwin", "arm64"): ("aarch64-apple-darwin", "3750b2e93f37e0c692657da574d7019a101c0084da05a790c83fd335bad973e4"),
    ("Darwin", "x86_64"): ("x86_64-apple-darwin", "af7825fcc69a2afc7a7aea55fc9af90e26421d8f20fe59df32e233c0b8a231c1"),
    ("Windows", "amd64"): ("x86_64-pc-windows-msvc", "71b2fef860abe467217a538ff31de02f5258807c0129f771846f87bd029aafc5"),
}


def install(directory):
    target, digest = RIPGREP[host()]
    suffix = ".exe" if os.name == "nt" else ""
    folder = f"ripgrep-{VERSION}-{target}"
    archive = folder + (".zip" if suffix else ".tar.gz")
    url = f"https://github.com/BurntSushi/ripgrep/releases/download/{VERSION}/{archive}"
    data = fetch(url, digest)
    with (zipfile.ZipFile(io.BytesIO(data)) if suffix else tarfile.open(fileobj=io.BytesIO(data))) as bundle:
        names = bundle.namelist() if suffix else bundle.getnames()
        for name in names:
            leaf = Path(name).name
            if name == folder + "/rg" + suffix:
                out = Path("bin") / leaf
            elif leaf.startswith(("LICENSE", "COPYING", "UNLICENSE")):
                out = Path("licenses/ripgrep") / leaf
            else:
                continue
            content = bundle.read(name) if suffix else bundle.extractfile(name).read()
            publish(directory, out, content, executable=leaf == "rg" + suffix)
    return target, digest


if __name__ == "__main__":
    install(Path(sys.argv[1]))
