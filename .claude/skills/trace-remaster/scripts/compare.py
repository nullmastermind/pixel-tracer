#!/usr/bin/env python3
"""Render a source PNG beside SVGs (or PNGs) made from it, as one PNG to look at.

    compare.py source.png sheet.png [a.svg b.svg ...] [--crop X,Y,W,H ...] [--no-source]

Rulers and --crop are in source pixels, whatever the viewBox of the SVGs.
Repeat --crop to get several crops on one sheet; --no-source leaves out the
source panel, which gives the others more room.
Without --crop, a row below shows each SVG small, on white and on black.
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
SHEET = 1900  # longest side of a sheet with several crops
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


def crop_box(text):
    box = tuple(map(float, text.split(",")))
    if len(box) != 4 or min(box[2:]) <= 0:
        raise ValueError
    return box


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("source", type=Path)
    ap.add_argument("sheet", type=Path)
    ap.add_argument("svg", type=Path, nargs="*")
    ap.add_argument("--crop", metavar="X,Y,W,H", type=crop_box, action="append")
    ap.add_argument("--no-source", action="store_true")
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
    if args.no_source and not args.svg:
        sys.exit("compare.py: --no-source leaves nothing to show")

    width, height = png_size(args.source)
    shown = args.svg if args.no_source else [args.source, *args.svg]
    crops = args.crop or [(0, 0, width, height)]

    def block(crop, panel):
        """Size on the sheet of all panels of one crop."""
        x, y, w, h = crop
        scale = panel / max(w, h)
        return len(shown) * (round(w * scale) + RULER + GAP), round(h * scale) + RULER + GAP

    def layout(cols, panel):
        """Size of one place on the sheet, and of the sheet."""
        sizes = [block(crop, panel) for crop in crops]
        bw, bh = max(s[0] for s in sizes), max(s[1] for s in sizes)
        return bw, bh, cols * bw, math.ceil(len(crops) / cols) * bh

    cols = min(range(1, len(crops) + 1), key=lambda c: max(layout(c, PANEL)[2:]))
    panel = PANEL
    while len(crops) > 1 and panel > 100 and max(layout(cols, panel)[2:]) > SHEET:
        panel -= 10
    bw, bh, total_w, total_h = layout(cols, panel)

    body, scales = [], []
    for c, (x, y, w, h) in enumerate(crops):
        scale = panel / max(w, h)
        scales.append(f"{scale:g}")
        pw, ph = round(w * scale), round(h * scale)
        step = nice_step(max(w, h))

        def ticks(start, length):
            n = math.ceil(start / step) * step
            while n <= start + length:
                yield n, (n - start) * scale
                n += step

        for i, path in enumerate(shown):
            left, top = c % cols * bw + i * (pw + RULER + GAP) + RULER, c // cols * bh + RULER
            body.append(
                f'<div style="left:{left}px;top:{top}px;width:{pw}px;height:{ph}px;overflow:hidden">'
                f'<img src="{html.escape(path.resolve().as_uri())}" style="left:{-x * scale}px;top:{-y * scale}px;'
                f'width:{width * scale}px;height:{height * scale}px;{"image-rendering:pixelated" if path.suffix.lower() != ".svg" else ""}">'
            )
            if path == args.source:
                body += [f'<div style="left:{p}px;top:0;width:1px;height:100%;background:#0036"></div>' for _, p in ticks(x, w)]
                body += [f'<div style="left:0;top:{p}px;width:100%;height:1px;background:#0036"></div>' for _, p in ticks(y, h)]
            body.append("</div>")
            body += [f'<div style="left:{left + p}px;top:{top - RULER + 8}px">{n}</div>' for n, p in ticks(x, w)]
            body += [f'<div style="left:{left - RULER + 2}px;top:{top + p - 6}px">{n}</div>' for n, p in ticks(y, h)]

    total_w = max(500, total_w)
    if not args.crop and args.svg:
        for path in args.svg:
            left = RULER
            for color, size in THUMBS:
                k = size / max(width, height)
                body.append(
                    f'<img src="{html.escape(path.resolve().as_uri())}" style="left:{left}px;top:{total_h}px;'
                    f'width:{width * k}px;height:{height * k}px;background:{color}">'
                )
                left += round(width * k) + GAP
            total_w = max(total_w, left)
            total_h += round(160 * height / max(width, height)) + GAP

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
    print(f"{args.sheet}: {total_w}x{total_h}, 1 source pixel = {', '.join(dict.fromkeys(scales))} screen pixels")


if __name__ == "__main__":
    main()
