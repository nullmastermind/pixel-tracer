#!/usr/bin/env python3
"""Render a source PNG beside SVGs (or PNGs) made from it, as one PNG to look at.

    compare.py source.png sheet.png [a.svg b.svg ...] [--crop X,Y,W,H]

Rulers and --crop are in source pixels, whatever the viewBox of the SVGs.
Without --crop a second row shows each SVG small, on white and on black.
Needs Chrome, Chromium or Edge; set BROWSER_BIN if it is not found.
"""
import argparse
import html
import math
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path

PANEL = 900  # longest side of a panel, in screen pixels
RULER = 26
GAP = 14
THUMBS = (("#fff", 64), ("#fff", 160), ("#111", 64), ("#111", 160))


def find_browser():
    names = ["google-chrome", "google-chrome-stable", "chromium", "chromium-browser", "chrome", "msedge"]
    paths = [os.environ.get("BROWSER_BIN")] + [shutil.which(n) for n in names]
    for root in ("PROGRAMFILES", "PROGRAMFILES(X86)", "LOCALAPPDATA"):
        base = os.environ.get(root)
        if base:
            paths += [f"{base}/Google/Chrome/Application/chrome.exe", f"{base}/Microsoft/Edge/Application/msedge.exe"]
    paths += [
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
        "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
    ]
    for path in paths:
        if path and Path(path).is_file():
            return path
    sys.exit("compare.py: no Chrome, Chromium or Edge found; set BROWSER_BIN")


def png_size(path):
    head = path.read_bytes()[:24]
    if head[:8] != b"\x89PNG\r\n\x1a\n":
        sys.exit(f"compare.py: {path} is not a PNG")
    return struct.unpack(">II", head[16:24])


def nice_step(length):
    raw = max(1, length / 14)
    power = 10 ** math.floor(math.log10(raw))
    return max(1, int(next(m * power for m in (1, 2, 5, 10) if m * power >= raw)))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("source", type=Path)
    ap.add_argument("sheet", type=Path)
    ap.add_argument("svg", type=Path, nargs="*")
    ap.add_argument("--crop", metavar="X,Y,W,H")
    args = ap.parse_intermixed_args()

    for path in [args.source, *args.svg]:
        if not path.is_file():
            sys.exit(f"compare.py: {path} not found")
    for path in args.svg:
        if path.suffix.lower() != ".svg":
            continue
        try:
            ET.parse(path)
        except ET.ParseError as err:
            sys.exit(f"compare.py: {path} is not valid XML: {err}")
    if args.sheet.suffix.lower() != ".png" or args.sheet.resolve() == args.source.resolve():
        sys.exit("compare.py: the sheet must be a PNG other than the source")

    width, height = png_size(args.source)
    x, y, w, h = map(float, args.crop.split(",")) if args.crop else (0, 0, width, height)
    scale = PANEL / max(w, h)
    pw, ph = round(w * scale), round(h * scale)
    step = nice_step(max(w, h))

    def ticks(start, length):
        n = math.ceil(start / step) * step
        while n <= start + length:
            yield n, (n - start) * scale
            n += step

    body = []
    for i, path in enumerate([args.source, *args.svg]):
        left, top = i * (pw + RULER + GAP) + RULER, RULER
        body.append(
            f'<div style="left:{left}px;top:{top}px;width:{pw}px;height:{ph}px;overflow:hidden">'
            f'<img src="{html.escape(path.resolve().as_uri())}" style="left:{-x * scale}px;top:{-y * scale}px;'
            f'width:{width * scale}px;height:{height * scale}px;{"image-rendering:pixelated" if i == 0 or path.suffix.lower() != ".svg" else ""}">'
        )
        if i == 0:
            body += [f'<div style="left:{p}px;top:0;width:1px;height:100%;background:#0036"></div>' for _, p in ticks(x, w)]
            body += [f'<div style="left:0;top:{p}px;width:100%;height:1px;background:#0036"></div>' for _, p in ticks(y, h)]
        body.append("</div>")
        body += [f'<div style="left:{left + p}px;top:8px">{n}</div>' for n, p in ticks(x, w)]
        body += [f'<div style="left:{left - RULER + 2}px;top:{top + p - 6}px">{n}</div>' for n, p in ticks(y, h)]

    total_w = max(500, (len(args.svg) + 1) * (pw + RULER + GAP))
    total_h = ph + RULER + GAP
    if not args.crop and args.svg:
        for i, path in enumerate(args.svg):
            left = (i + 1) * (pw + RULER + GAP) + RULER
            for color, size in THUMBS:
                k = size / max(width, height)
                body.append(
                    f'<img src="{html.escape(path.resolve().as_uri())}" style="left:{left}px;top:{total_h}px;'
                    f'width:{width * k}px;height:{height * k}px;background:{color}">'
                )
                left += size + GAP
        total_h += 160 + GAP

    page = (
        '<!doctype html><meta charset="utf-8"><style>body{margin:0;background:#8ac;overflow:hidden;'
        "font:11px sans-serif}div,img{position:absolute}</style>" + "".join(body)
    )
    args.sheet.unlink(missing_ok=True)
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as tmp:
        file = Path(tmp, "sheet.html")
        file.write_text(page, encoding="utf-8")
        run = subprocess.run(
            [find_browser(), "--headless", "--disable-gpu", "--hide-scrollbars", f"--user-data-dir={tmp}/profile",
             f"--window-size={total_w},{total_h}", f"--screenshot={args.sheet.resolve()}", file.as_uri()],
            capture_output=True, text=True, timeout=120,
        )
    if not args.sheet.is_file():
        sys.exit(f"compare.py: the browser wrote no image\n{run.stderr}")
    print(f"{args.sheet}: {total_w}x{total_h}, 1 source pixel = {scale:g} screen pixels")


if __name__ == "__main__":
    main()
