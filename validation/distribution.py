"""Check release inputs without a network connection or a working Luvi."""
from pathlib import Path
import re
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
    @classmethod
    def setUpClass(cls):
        raw = subprocess.check_output(["git", "ls-files", "-z"], cwd=ROOT)
        cls.tracked = set(raw.decode().rstrip("\0").split("\0"))

    def test_inventory(self):
        areas = ("adapters/fresh/", "cli/", "doc/", "docs/", "licenses/", "lua/", "plugin/")
        files = {"LICENSE", "README.md", "scripts/build.py"}
        files.update(name for name in self.tracked if name.startswith(areas))
        self.assertCountEqual(package.SOURCE, files)
        for name in package.SOURCE:
            build.source(name)

    def test_command_reference(self):
        def read(name):
            return (ROOT / name).read_text(encoding="utf-8")

        commands = re.findall(r'^cmd\("(Scoper\w+)"', read("plugin/scoper.lua"), re.M)
        self.assertTrue(commands)
        self.assertCountEqual(commands, re.findall(r"\*:(Scoper\w+)\*", read("doc/scoper.txt")))
        self.assertSetEqual(set(commands), set(re.findall(r":(Scoper\w+)", read("docs/neovim.md"))))

    def test_guide_links(self):
        # Scoper uses inline links and plain Markdown headings. Check tracked
        # paths with exact casing even on case-insensitive build hosts.
        guides = {}
        for name in self.tracked:
            if name.endswith(".md"):
                guide = (ROOT / name).read_text(encoding="utf-8")
                guides[name] = re.sub(r"^(```|~~~).*?^\1.*?$", "", guide, flags=re.M | re.S)
        for name, guide in guides.items():
            for link in re.findall(r"\]\(([^)]+)\)", guide):
                if "://" in link:
                    continue
                path, _, anchor = link.partition("#")
                target = (ROOT / name).parent / path if path else ROOT / name
                relative = target.resolve().relative_to(ROOT).as_posix()
                with self.subTest(guide=name, link=link):
                    self.assertIn(relative, self.tracked)
                    if anchor:
                        headings = re.findall(r"^#+ (.+)$", guides[relative], re.M)
                        self.assertIn(anchor, {
                            re.sub(r"[^\w -]", "", title.lower()).replace(" ", "-")
                            for title in headings
                        })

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
