"""Check release inputs without a network connection or a working Luvi."""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import build
import package


class Distribution(unittest.TestCase):
    def test_inventory(self):
        files = subprocess.check_output([
            "git", "ls-files", "-z", "--", "adapters/fresh", "cli", "doc", "docs",
            "licenses", "lua", "plugin", "scripts/build.py", "README.md", "LICENSE",
        ], cwd=ROOT).decode().strip("\0").split("\0")
        self.assertCountEqual(package.SOURCE, files)
        for name in package.SOURCE:
            build.source(name)

    def test_offline_build_ignores_unlisted_files_and_refuses_links(self):
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder).resolve()
            checkout = base / "checkout"
            package.copy_sources(checkout)
            runtime, binary = base / "runtime", base / "scoper"
            runtime.write_bytes(b"test runtime")
            with patch.object(build, "ROOT", checkout):
                build.build(runtime, binary)
                original = binary.read_bytes()
                for extra in ("cli/local.lua", "licenses/.env", "doc/tags", "lua/custom.lua"):
                    (checkout / extra).write_text("private fixture", encoding="utf-8")
                release = base / "release"
                package.copy_sources(release)
                self.assertCountEqual(package.SOURCE, [
                    path.relative_to(release).as_posix() for path in release.rglob("*") if path.is_file()
                ])
                build.build(runtime, binary)
                self.assertEqual(original, binary.read_bytes())
                with zipfile.ZipFile(binary) as archive:
                    self.assertCountEqual(archive.namelist(), map(build.bundle_path, build.BUNDLE))
                # Some Windows runners cannot create symlinks.
                try:
                    (base / "output").symlink_to(binary)
                except (OSError, NotImplementedError):
                    return
                with self.assertRaises(ValueError):
                    build.build(runtime, base / "output")
                (checkout / "cli").rename(base / "outside")
                (checkout / "cli").symlink_to(base / "outside", target_is_directory=True)
                with self.assertRaises(ValueError):
                    build.build(runtime, binary)
                self.assertEqual(original, binary.read_bytes())


if __name__ == "__main__":
    unittest.main()
