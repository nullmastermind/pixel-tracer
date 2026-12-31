#!/usr/bin/env python3
"""Build a remaster from its work folder.

    build.py work/<name> out.svg [--only module,module]

The folder holds one Python module per layer of depth, and scene.py:

    SOURCE = 'src.png'           # the image, beside scene.py
    LAYERS = ['sky', 'house']    # modules, back to front
    SCALE = 2                    # viewBox units per source pixel
    BACKDROP = '#0d1a22'         # optional: a colour under everything, for full scenes

A module starts with `from kit import *` (see kit.py) and has make(), which returns
the SVG of its layer in source pixels. Layers build in parallel, so one that needs
points or data of another imports it. --only builds some layers, to look at them alone.
Needs numpy and opencv-python.
"""
import argparse
import importlib
import os
import sys
import time
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path


def build(folder, module):
    sys.path[:0] = [p for p in (folder, str(Path(__file__).parent)) if p not in sys.path]
    start = time.time()
    import kit
    layer = importlib.import_module(module)
    kit.begin(module)
    return module, layer.make(), ''.join(kit.defs), time.time() - start


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("folder", type=Path)
    ap.add_argument("out", type=Path)
    ap.add_argument("--only", metavar="MODULE,...")
    args = ap.parse_args()
    try:
        import cv2  # noqa: F401  (brings numpy)
    except ImportError:
        sys.exit("build.py: needs numpy and opencv-python (pip install numpy opencv-python)")
    if not (args.folder / "scene.py").is_file():
        sys.exit(f"build.py: no scene.py in {args.folder}; see --help")
    folder = str(args.folder.resolve())
    sys.path.insert(0, folder)
    scene = importlib.import_module("scene")
    os.environ["REMASTER_SOURCE"] = str(args.folder.resolve() / scene.SOURCE)
    os.environ["REMASTER_SCALE"] = str(scene.SCALE)
    layers = args.only.split(",") if args.only else scene.LAYERS

    with ProcessPoolExecutor(min(4, len(layers))) as pool:
        built = list(pool.map(build, [folder] * len(layers), layers))
    sys.path.insert(0, str(Path(__file__).parent))
    from kit import H, W

    w, h, back = W * scene.SCALE, H * scene.SCALE, getattr(scene, "BACKDROP", None)
    svg = (
        f'<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 {w} {h}" width="{w}" height="{h}">'
        f'<defs>{"".join(b[2] for b in built)}</defs><g transform="scale({scene.SCALE})">'
        + (f'<path fill="{back}" d="M0 0H{W}V{H}H0Z"/>' if back else "")
        + "".join(b[1] for b in built) + "</g></svg>"
    )
    args.out.write_text(svg, encoding="utf-8")
    for module, body, defs, took in built:
        print(f"{module}: {(len(body) + len(defs)) / 1e3:.0f} KB, {took:.1f} s")
    print(f"{args.out}: {len(svg) / 1e6:.2f} MB")


if __name__ == "__main__":
    main()
