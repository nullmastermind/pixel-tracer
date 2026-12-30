"""Trace every case with pixel-tracer and compare with the reference files.

python compare.py <dir> [pixel-tracer]     exit status 1 if anything differs
"""
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
folder = Path(sys.argv[1]).resolve()
exe = sys.argv[2] if len(sys.argv) > 2 else next(str(p) for p in (ROOT / "zig-out/bin").glob("pixel-tracer*") if p.suffix != ".pdb")


def layers(svg):
    return re.findall(rb'style="fill:([^"]*)"\s+d="([^"]*)"', svg)


def run(line):
    name, settings = line.split(" ", 1)
    ref_file = folder / f"{name}.ref.svg"
    if not ref_file.exists():
        return name, settings, "no reference", ""
    actions = f"select-all;selection-trace:{settings};export-filename:{name}.out.svg;export-do;"
    r = subprocess.run([exe, "--headless", f"--actions={actions}", f"{name}.png"], cwd=folder, capture_output=True, text=True)
    if r.returncode != 0:
        return name, settings, "failed", r.stderr.strip()
    ref, out = ref_file.read_bytes(), (folder / f"{name}.out.svg").read_bytes()
    if ref == out:
        return name, settings, "same", len(layers(ref))
    a, b = layers(ref), layers(out)
    if a == b:
        at = next(i for i, (x, y) in enumerate(zip(ref + b"\0", out + b"\0")) if x != y)
        return name, settings, "document differs", f"{ref[max(0, at - 60):at + 60]} / {out[max(0, at - 60):at + 60]}"
    if [c for c, _ in a] != [c for c, _ in b]:
        return name, settings, "colors differ", f"{len(a)} / {len(b)} layers"
    bad = [i for i, (x, y) in enumerate(zip(a, b)) if x != y]
    x, y = a[bad[0]][1], b[bad[0]][1]
    at = next((i for i, (p, q) in enumerate(zip(x, y)) if p != q), min(len(x), len(y)))
    return name, settings, "paths differ", f"{len(bad)} of {len(a)} layers; {x[max(0, at - 30):at + 30]} / {y[max(0, at - 30):at + 30]}"


cases = (folder / "cases.txt").read_text().splitlines()
with ThreadPoolExecutor(8) as pool:
    results = list(pool.map(run, cases))
counts = {}
for name, settings, status, info in results:
    counts[status] = counts.get(status, 0) + 1
    if status != "same":
        print(f"{name} [{settings}] {status}: {info}")
total = sum(n for *_, s, n in results if s == "same")
print(f"{len(results)} cases, {total} identical layers:", ", ".join(f"{k} {v}" for k, v in counts.items()))
sys.exit(counts.get("same", 0) != len(results))
