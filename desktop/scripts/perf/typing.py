#!/usr/bin/env python3
"""Compare local address bar suggestions at two Git revisions, without launching Tuff."""
import argparse
import os
from pathlib import Path
from statistics import mean, median, quantiles
import subprocess
import tempfile

here = Path(__file__).resolve().parent
root = here.parents[2]
sources = ["Model/History", "Model/Bookmarks", "Support/DataFile", "Support/DataKinds", "Support/FoundationExtensions"]


def build(folder, revision):
    def source(name):
        return subprocess.check_output(["git", "show", f"{revision}:shared/{name}.swift"], cwd=root, text=True)

    folder.mkdir()
    for name in sources:
        (folder / (Path(name).name + ".swift")).write_text(source("TuffKit/" + name))
    # Paths, DataFileNotices and HistoryHost are sufficient for the two stores.
    host, marker, _ = source("HostContract").partition("enum ContentBlockerHost")
    if not marker:
        raise RuntimeError("Check which host definitions the stores need in this revision")
    (folder / "Host.swift").write_text(host)
    (folder / "main.swift").write_text((here / "typing.swift").read_text())
    binary = folder / "bench"
    subprocess.run(["swiftc", "-O", "-whole-module-optimization", "-swift-version", "5",
                    *sorted(folder.glob("*.swift")), "-o", binary], check=True)
    return binary


def compare(folder, before, after):
    binaries = [build(folder / "old", before), build(folder / "new", after)]
    samples = [[], []]
    # A deterministic dictionary order also fixes the order of equally ranked hits.
    env = dict(os.environ, SWIFT_DETERMINISTIC_HASHING="1")
    expected = None
    for index in (0, 1, 1, 0, 0, 1):
        run = subprocess.run([binaries[index]], env=env, capture_output=True, text=True, check=True)
        if expected is not None and expected != run.stderr:
            raise RuntimeError("Site completion or ordered suggestion URLs changed")
        expected = run.stderr
        samples[index].extend(line.split() for line in run.stdout.splitlines())
    print("Thread CPU in ms per key. Each size has 15 passes over seven queries.")
    for size in ("2000", "20000"):
        print(f"\n{size} pages         before     after    speedup")
        for label, first, last, stat in [
            ("First letter", 1, 1, median), ("Second", 2, 2, median), ("Third onward", 3, 256, median),
            ("All, median", 1, 256, median), ("All, mean", 1, 256, mean),
            ("All, p95", 1, 256, lambda xs: quantiles(xs, n=20)[-1]),
        ]:
            old, new = [stat([int(row[-1]) / 1e6 for row in rows
                              if row[0] == size and first <= len(row[1]) <= last]) for rows in samples]
            print(f"{label:16} {old:9.4f} {new:9.4f} {old/new:9.2f}×")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before")
    parser.add_argument("after", nargs="?", default="HEAD")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as workspace:
        compare(Path(workspace), args.before, args.after)
