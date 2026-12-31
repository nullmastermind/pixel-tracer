#!/usr/bin/env python3
"""Find the pixel grid of pixel art, and repair it where it is off.

    regrid.py image fixed.png [--cell W | --cell WxH]

Art pixels ("cells") should be equal square blocks. They are not after a resize
by a fraction, a blurry resize, a lossy save, or in generated pixel art. Prints
one verdict line, which starts with:

    native    one file pixel per art pixel, or no pixel art: nothing written
    on-grid   equal, clean blocks: nothing written
    off-grid  fixed.png written, with every cell as one flat square block

--cell gives the cell size in file pixels, when you can see a grid that the
verdict missed or got wrong; the cuts still follow the edges in the image.
Needs Pillow and numpy.
"""
import argparse
import sys
from pathlib import Path

import numpy as np
from PIL import Image

MIN_BLOCK = 3  # smaller blocks fall under the tracer's --speckles 4
MIN_CELLS = 8
WALK_SCORE = 0.7  # share of the edges on the grid, 0 = as in a random image
DIP = 0.55  # error at the true cell count, against that of its neighbours


def load(path):
    rgba = np.asarray(Image.open(path).convert("RGBA"), dtype=np.float32)
    alpha = rgba[..., 3:]
    return rgba, np.concatenate([rgba[..., :3] * alpha / 255, alpha], axis=2)


def exact_cell(img):
    """Cell size if every change of color is on one regular grid, else 1."""
    cell = 0
    for axis in (0, 1):
        change = np.abs(np.diff(img, axis=axis)).max(axis=(1 - axis, 2))
        cell = np.gcd(cell, np.gcd.reduce(np.diff(np.flatnonzero(change > 2)), initial=0))
    return max(1, int(cell))


def thin(img, axis, limit):
    """The image with `axis` first, and at most `limit` lines across it."""
    img = np.moveaxis(img, axis, 0)
    return img[:, :: max(1, -(-img.shape[1] // limit))]


def resample(cells, n, linear, nudge=0):
    pos = (np.arange(n) + 0.5) * len(cells) / n
    if not linear:
        return cells[np.clip((pos + nudge).astype(int), 0, len(cells) - 1)]
    pos = np.clip(pos - 0.5, 0, len(cells) - 1)
    low = np.minimum(pos.astype(int), len(cells) - 2)
    part = (pos - low)[:, None].astype(np.float32)
    return cells[low] * (1 - part) + cells[low + 1] * part


def uniform_count(img, axis):
    """Number of cells along `axis` if the whole image was resized from them."""
    lines = thin(img, axis, 64)
    n = len(lines)
    lines = lines.reshape(n, -1)
    counts = np.arange(MIN_CELLS, int(n / 1.9))
    if len(counts) < 8:
        return None
    best = None
    # Programs differ in which side a line on the very border of a cell goes to.
    for linear, nudge in ((False, 1e-3), (False, -1e-3), (True, 0)):
        error = np.array([np.abs(resample(resample(lines, c, linear), n, linear, nudge) - lines).mean() for c in counts])
        for i in range(len(counts)):
            near = np.median(np.concatenate([error[max(0, i - 4) : max(0, i - 1)], error[i + 2 : i + 5]]))
            dip = error[i] / max(near, 1e-6)
            if dip < DIP and near > 0.3 and (best is None or dip < best[0] * 0.8):
                best = (dip, int(counts[i]))
    return best and best[1]


def edges(img, axis):
    """Strength of the change of color before each line, above that of noise."""
    diff = np.abs(np.diff(thin(img, axis, 1024), axis=0)).max(axis=2)
    prof = np.clip(diff - 10, 0, 80).sum(axis=1)
    return np.concatenate([[0], np.maximum(prof - np.median(prof), 0)])


def gather(prof):
    """Give each peak the strength of its blurred sides."""
    left, right = np.roll(prof, 1), np.roll(prof, -1)
    left[0] = right[-1] = 0
    return np.where((prof > left) & (prof >= right), prof + left + right, 0)


def walk(profs, cells):
    """For each profile and cell size: cuts about one cell apart through the
    strongest edges, and the share of all edge strength that they hold, less a
    cost for uneven steps."""
    profs, cells = np.asarray(profs, dtype=np.float64), np.asarray(cells, dtype=np.float64)
    rows, n = np.arange(len(profs)), profs.shape[1]
    slack = np.maximum(1, np.round(cells * 0.25))
    first = np.maximum(1, np.floor(cells) - slack).astype(int)
    last = (np.ceil(cells) + slack).astype(int)
    steps = first[:, None] + np.arange((last - first).max() + 1)
    cost = 2 * profs.mean(axis=1, keepdims=True) * ((steps - cells[:, None]) / slack[:, None]) ** 2
    cost[steps > last[:, None]] = np.inf
    pad = steps.max()  # keeps i - steps inside the array
    best = np.full((len(profs), pad + n), -np.inf)
    back = np.full((len(profs), n), -1)
    for i in range(n):
        value = best[rows[:, None], pad + i - steps] - cost
        j = value.argmax(axis=1)
        top = value[rows, j]
        go = np.isfinite(top) & ((top > 0) | (i > last))
        best[:, pad + i] = profs[:, i] + np.where(go, top, 0)
        back[go, i] = i - steps[rows, j][go]
    result = []
    for r in rows:
        tail = max(0, n - last[r])
        i = tail + int(best[r, pad + tail :].argmax())
        cuts = []
        while i >= 0:
            cuts.append(int(i))
            i = back[r, i]
        result.append((cuts[::-1], best[r, pad + cuts[0]] / max(profs[r].sum(), 1e-6)))
    return result


def walk_cell(img):
    """Best cell size for uneven cells, and how far above chance it scores."""
    rng = np.random.default_rng(0)
    profs = [edges(img, 1), edges(img, 0)]
    sizes, size = [], 3.0
    while size <= min(len(p) for p in profs) / MIN_CELLS:
        sizes.append(size)
        size = max(size + 0.5, size * 1.05)
    if not sizes or min(p.sum() for p in profs) == 0:
        return None, 0
    scores = []
    for prof in profs:
        batch = [gather(prof)] + [gather(rng.permutation(prof)) for _ in range(5)]
        runs = walk(np.repeat(batch, len(sizes), axis=0), sizes * len(batch))
        share = np.array([r[1] for r in runs]).reshape(len(batch), -1)
        chance = share[1:].mean(axis=0)
        scores.append((share[0] - chance) / np.maximum(1 - chance, 1e-6))
    scores = np.maximum(np.min(scores, axis=0), 0)
    pick = np.flatnonzero(scores >= 0.9 * scores.max())[-1]
    size = sizes[pick]
    for _ in range(2):  # the sizes tried are coarse; take the step really found
        size = float(np.mean([np.median(np.diff(cuts(img, axis, size))) for axis in (0, 1)]))
    return size, float(scores[pick])


def cuts(img, axis, cell):
    return walk([gather(edges(img, axis))], [cell])[0][0]


def close_cuts(inner, n, cell):
    """Add the image borders, without leaving a sliver of a cell there."""
    inner = [c for c in inner if cell * 0.4 <= c <= n - cell * 0.4]
    return [0, *inner, n]


def sample(rgba, xs, ys):
    """One color per cell: that of its middle, away from the blurred edges."""
    out = np.zeros((len(ys) - 1, len(xs) - 1, 4), np.uint8)

    def middle(a, b):
        m = (b - a) / 3
        low = min(int(np.floor(a + m + 0.5)), b - 1)
        return slice(low, max(low + 1, int(np.floor(b - m + 0.5))))

    for j in range(len(ys) - 1):
        for i in range(len(xs) - 1):
            block = rgba[middle(ys[j], ys[j + 1]), middle(xs[i], xs[i + 1])].reshape(-1, 4)
            main = block[np.abs(block - np.median(block, axis=0)).sum(axis=1).argmin()]
            like = np.abs(block - main).max(axis=1) <= 24  # evens out noise, keeps other colors out
            out[j, i] = np.round(block[like].mean(axis=0))
    return out


def misfit(img, xs, ys):
    """How far the image is from flat cells with these cuts."""
    flat = np.repeat(np.repeat(sample(img, xs, ys), np.diff(ys), 0), np.diff(xs), 1)
    return float(np.abs(flat - img).mean())


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("image", type=Path)
    ap.add_argument("fixed", type=Path)
    ap.add_argument("--cell", metavar="W[xH]")
    args = ap.parse_args()
    if args.fixed.suffix.lower() != ".png" or args.fixed.resolve() == args.image.resolve():
        sys.exit("regrid.py: the fixed image must be a PNG other than the input")
    try:
        rgba, img = load(args.image)
    except OSError as err:
        sys.exit(f"regrid.py: {err}")
    h, w = img.shape[:2]

    if args.cell:
        size = [float(v) for v in args.cell.lower().split("x")]
        cw, ch, how = size[0], size[-1], "cell size given"
        xs, ys = close_cuts(cuts(img, 1, cw), w, cw), close_cuts(cuts(img, 0, ch), h, ch)
    else:
        cell = exact_cell(img)
        if cell > 1:
            print(f"on-grid: clean {cell}x{cell} blocks")
            return
        nx, ny = uniform_count(img, 1), uniform_count(img, 0)
        uniform = nx and ny and abs(w / nx - h / ny) < 0.04 * w / nx
        cw, score = walk_cell(img)
        options = []
        if uniform:
            grid = [round(i * w / nx) for i in range(nx + 1)], [round(i * h / ny) for i in range(ny + 1)]
            options.append((misfit(img, *grid), w / nx, h / ny, "resized as a whole", grid))
        if cw and score >= WALK_SCORE:
            grid = close_cuts(cuts(img, 1, cw), w, cw), close_cuts(cuts(img, 0, cw), h, cw)
            if uniform and cw > 1.4 * w / nx:
                options = []  # a cropped resize also fits halves or thirds of its cells
            options.append((misfit(img, *grid) * 1.05, cw, cw, f"uneven cells, score {score:.2f}", grid))
        if not options:
            print(f"native: no larger grid found (best guess {cw or 0:.1f} px, score {score:.2f}, needs {WALK_SCORE})")
            return
        _, cw, ch, how, (xs, ys) = min(options, key=lambda o: o[0])

    cells = sample(rgba, xs, ys)
    block = max(MIN_BLOCK, round((cw + ch) / 2))
    Image.fromarray(cells).resize((cells.shape[1] * block, cells.shape[0] * block), Image.NEAREST).save(args.fixed)
    print(
        f"off-grid: cells of about {cw:.2f}x{ch:.2f} px ({how}); wrote {args.fixed}: "
        f"{cells.shape[1]}x{cells.shape[0]} cells as {block}x{block} blocks"
    )


if __name__ == "__main__":
    main()
