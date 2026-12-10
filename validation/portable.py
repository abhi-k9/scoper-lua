"""Exercise the packaged executable, including differential checks with the pinned editor."""
import argparse
import itertools
import json
import os
from pathlib import Path
import random
from statistics import median
import subprocess
from tempfile import TemporaryDirectory
import time

ORACLE = Path(__file__).with_name("matcher_oracle.lua").resolve()


def exercise(executable, reference, nvim):
    with TemporaryDirectory(prefix="scoper test ") as temp:
        base = Path(temp).resolve()
        root = base / "repo"
        outside = base / "library"
        (root / "src").mkdir(parents=True)
        (root / "src" / "x.cpp").touch()
        (outside / "sub").mkdir(parents=True)
        # Module search paths inherited by a native runtime must not allow the
        # project to substitute a library for the one embedded in the program.
        (root / "scoper").mkdir()
        (root / "scoper" / "path.lua").write_text('error("loaded project code")')
        env = dict(os.environ, PATH="", LUA_PATH=str(root / "?.lua"))
        cmd = [str(executable), "api", "--protocol", "1"]

        def call(arguments, data=None, expected=0):
            result = subprocess.run(arguments, input=data, cwd=root, env=env, capture_output=True, timeout=15)
            if result.returncode != expected:
                raise AssertionError((result.returncode, result.stderr, result.stdout))
            return json.loads(result.stdout)

        paths = [str(outside / name) for name in ("x.cpp", "sub/a.hpp", "sub/generated/y.cpp")]
        paths += [f"{prefix}{name}" for prefix, name in itertools.product(
            ("", "src/", "src/deep/", "src/generated/", "scripts/", "../library/sub/"),
            ("x.cpp", "Y.CPP", "é.hpp", "bar0.cpp", "Å.rs", "a b.py", "-a", "~draft", "$test", "ß.h"),
        )]
        if os.name == "nt":
            paths += [r"C:\Root\Thing.cpp", r"\\server\share\work\x.cpp", r"\\?\C:\Root\thing.cpp"]
        paths += ["src/../src/x.cpp", str(root / "src" / "x.cpp"), "missing/x.cpp"]
        patterns = ["src", "src/**/[!a-y]*", "**/*.{cpp,hpp}", "src/{deep,generated}/**",
                    "**/[À-ž].*", "src/x.cpp", str(outside / "**" / "*.cpp"), "missing",
                    str(outside / "sub"), "-x", "scripts", "src/**", "src/foo*/bar?.cpp"]
        excludes = ["generated", "*.hpp", "/src/deep/**", "**/[!b]*.py", "**/{x,ß}.*", "bar[0-9].cpp"]
        rng = random.Random(209)
        cases = [([], [], False), ([], excludes, False), ([], excludes, True)]
        cases += [([pattern], [], True) for pattern in patterns]
        cases += [(rng.sample(patterns, rng.randrange(5)), rng.sample(excludes, rng.randrange(4)), True)
                  for _ in range(40)]
        requests = []
        for include, exclude, enabled in cases:
            snapshot = dict(enabled=enabled, definition=dict(include=include, exclude=exclude))
            for op in ("scope.match", "scope.query"):
                payload = dict(snapshot=snapshot)
                if op == "scope.match":
                    payload["paths"] = paths
                requests.append(dict(protocol=1, id=str(len(requests)), op=op,
                                     project_root=str(root), input=payload))
        source = base / "queries.json"
        source.write_text(json.dumps(requests), encoding="utf-8")
        expected = json.loads(subprocess.check_output(
            [str(nvim), "--headless", "--noplugin", "-i", "NONE", "-u", "NONE", "-l",
             str(ORACLE), str(reference / "scoper.nvim"), str(source)], cwd=base, timeout=25))
        assert len(expected) == len(requests), "oracle response count differs"
        for request, answer in zip(requests, expected):
            response = call(cmd, json.dumps(request).encode())
            assert response == dict(protocol=1, id=request["id"], ok=True, result=answer), (request, response, answer)

        for data in (b"[]", b"{}", b"{", b" " * (1024 * 1024 + 1)):
            assert not call(cmd, data, 2)["ok"]
        for invalid_id in (b"\xff", b"\xc0\xaf", b"\xed\xa0\x80", b"\xf4\x90\x80\x80"):
            payload = json.dumps(dict(requests[0], id="ID")).encode().replace(b'"ID"', b'"' + invalid_id + b'"')
            assert call(cmd, payload, 2)["error"]["code"] == "invalid_json"
        bracket = base / "external[ab]"
        bracket.mkdir()
        definition = dict(include=[str(bracket / "**" / "*.cpp")], exclude=[])
        request = dict(requests[0], input=dict(
            snapshot=dict(enabled=True, definition=definition),
            paths=[str(bracket / "x.cpp"), str(base / "externala" / "x.cpp")],
        ))
        assert call(cmd, json.dumps(request).encode())["result"]["matches"] == [True, False]
        bad = dict(requests[0], protocol=2)
        assert call(cmd, json.dumps(bad).encode(), 2)["error"]["code"] == "unsupported_protocol"
        cold = []
        for _ in range(25):
            start = time.perf_counter()
            response = call([str(executable), "version", "--json"])
            assert response["result"]["protocols"] == [1]
            cold.append(1000 * (time.perf_counter() - start))
        print(f"{len(requests)} differential requests, {len(cases)*len(paths)} path decisions; "
              f"version process wall time median {median(cold):.2f} ms, p95 {sorted(cold)[23]:.2f} ms")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    parser.add_argument("reference", type=Path)
    parser.add_argument("--nvim", default="nvim")
    args = parser.parse_args()
    exercise(args.executable.resolve(), args.reference.resolve(), args.nvim)
