"""Write test images and trace settings: python corpus.py <dir> <seed> <count>

Creates <dir>/NNNN.png and <dir>/cases.txt with one "NNNN settings" per line.
"""
import random
import shutil
import struct
import sys
import zlib
from pathlib import Path

import numpy as np

ADAM7 = [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)]


def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


def pack_rows(samples, depth, rng):
    """samples: h x w x channels integers. Returns filtered scanlines."""
    h, w, c = samples.shape
    bpp = max(1, c * depth // 8)
    if depth == 16:
        rows = samples.astype(">u2").tobytes()
        rows = np.frombuffer(rows, np.uint8).reshape(h, -1)
    elif depth == 8:
        rows = samples.astype(np.uint8).reshape(h, -1)
    else:
        bits = ((samples.reshape(h, -1)[:, :, None] >> np.arange(depth - 1, -1, -1)) & 1).astype(np.uint8)
        rows = np.packbits(bits.reshape(h, -1), axis=1)
    rows = rows.astype(np.int32)
    prev = np.zeros(rows.shape[1], np.int32)
    out = bytearray()
    for row in rows:
        left = np.concatenate([np.zeros(bpp, np.int32), row])[: len(row)]
        corner = np.concatenate([np.zeros(bpp, np.int32), prev])[: len(row)]
        f = rng.randrange(5)
        if f == 0:
            pred = 0
        elif f == 1:
            pred = left
        elif f == 2:
            pred = prev
        elif f == 3:
            pred = (left + prev) // 2
        else:
            p = left + prev - corner
            pa, pb, pc = abs(p - left), abs(p - prev), abs(p - corner)
            pred = np.where((pa <= pb) & (pa <= pc), left, np.where(pb <= pc, prev, corner))
        out.append(f)
        out += ((row - pred) & 255).astype(np.uint8).tobytes()
        prev = row
    return bytes(out)


def write_png(path, samples, color, depth, rng, extra=(), interlace=False):
    h, w, _ = samples.shape
    if interlace:
        raw = b""
        for x0, y0, dx, dy in ADAM7:
            part = samples[y0::dy, x0::dx]
            if part.size:
                raw += pack_rows(part, depth, rng)
    else:
        raw = pack_rows(samples, depth, rng)
    data = zlib.compress(raw, rng.choice([0, 1, 6, 9]))
    cut = rng.randrange(len(data) + 1)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, depth, color, 0, 0, int(interlace)))
    for kind, body in extra:
        png += chunk(kind, body)
    png += chunk(b"IDAT", data[:cut]) + chunk(b"IDAT", data[cut:]) + chunk(b"IEND", b"")
    path.write_bytes(png)


def blobs(rng, nr, w, h, colors):
    """Index image made of random shapes: rectangles, discs, lines, noise."""
    im = np.zeros((h, w), np.int64)
    yy, xx = np.mgrid[0:h, 0:w]
    for _ in range(rng.randrange(1, 60)):
        c = rng.randrange(colors)
        x, y = rng.randrange(w), rng.randrange(h)
        r = rng.randrange(1, max(2, min(w, h) // 2 + 1))
        shape = rng.randrange(4)
        if shape == 0:
            im[y : y + r, x : x + rng.randrange(1, w + 1)] = c
        elif shape == 1:
            im[(xx - x) ** 2 + (yy - y) ** 2 <= r * r] = c
        elif shape == 2:
            a, b = rng.randrange(-5, 6), rng.randrange(-5, 6)
            im[abs(a * (xx - x) + b * (yy - y)) <= rng.randrange(1, 8)] = c
        else:
            im[nr.random((h, w)) < rng.choice([0.002, 0.02, 0.2])] = c
    return im


def picture(rng, nr, w, h):
    """An RGBA picture (h x w x 4, 8 bit)."""
    kind = rng.randrange(5)
    if kind <= 1:  # pixel art
        n = rng.choice([2, 3, 5, 16, 40])
        palette = nr.integers(0, 256, (n, 4))
        palette[:, 3] = 255
        if rng.random() < 0.6:
            palette[0] = 0
        if rng.random() < 0.4:
            palette[:, 3] = nr.integers(0, 256, n)
        im = palette[blobs(rng, nr, w, h, n)]
    elif kind == 2:  # smooth gradients
        yy, xx = np.mgrid[0:h, 0:w]
        f = [rng.uniform(0.005, 0.2) for _ in range(8)]
        im = np.stack([127.5 + 127 * np.sin(xx * f[2 * i] + yy * f[2 * i + 1] + i) for i in range(4)], -1)
        if rng.random() < 0.7:
            im[:, :, 3] = 255
        im = im + nr.normal(0, rng.choice([0, 2, 12]), im.shape)
    elif kind == 3:  # noise
        im = nr.integers(0, 256, (h, w, 4))
        im[:, :, 3] = 255
    else:  # shaded shapes on a transparent background
        n = 6
        palette = nr.integers(0, 256, (n, 4))
        palette[:, 3] = 255
        palette[0] = 0
        idx = blobs(rng, nr, w, h, n)
        im = palette[idx].astype(float)
        im[:, :, :3] += (np.mgrid[0:h, 0:w][0] * 0.5)[:, :, None]
    return np.clip(im, 0, 255).astype(np.int64)


def encode(path, im, rng, nr):
    h, w, _ = im.shape
    extra = []
    r = rng.random()
    if r < 0.25:
        ppm = rng.choice([2835, 3780, 3779, 5906, 11811, 7874])
        ppm_y = ppm if rng.random() < 0.7 else rng.choice([2835, 5906])
        extra.append((b"pHYs", struct.pack(">IIB", ppm, ppm_y, 1)))
    elif r < 0.35:
        values = [1, 1, 2, 3, 7, 19, 20, 72, 300, 1000, 40000, 1000003, 0]
        extra.append((b"pHYs", struct.pack(">IIB", rng.choice(values), rng.choice(values), rng.randrange(2))))
    interlace = rng.random() < 0.25
    kind = rng.choice(["rgba", "rgba", "rgba", "rgb", "rgb", "rgbkey", "pal", "pal", "gray", "graya", "rgba16", "rgb16", "gray16"])
    if kind == "rgba":
        return write_png(path, im, 6, 8, rng, extra, interlace)
    if kind == "rgb":
        return write_png(path, im[:, :, :3], 2, 8, rng, extra, interlace)
    if kind == "rgbkey":
        k = im[rng.randrange(h), rng.randrange(w), :3]
        extra.append((b"tRNS", struct.pack(">HHH", *(int(v) for v in k))))
        return write_png(path, im[:, :, :3], 2, 8, rng, extra, interlace)
    if kind == "pal":
        depth = rng.choice([1, 2, 4, 8])
        n = rng.randrange(1, 2**depth + 1)
        palette = nr.integers(0, 256, (n, 3)).astype(np.uint8)
        extra.append((b"PLTE", palette.tobytes()))
        if rng.random() < 0.6:
            extra.append((b"tRNS", nr.integers(0, 256, rng.randrange(1, n + 1)).astype(np.uint8).tobytes()))
        return write_png(path, blobs(rng, nr, w, h, n)[:, :, None], 3, depth, rng, extra, interlace)
    if kind == "gray":
        depth = rng.choice([1, 2, 4, 8])
        g = im[:, :, :1] >> (8 - depth)
        if rng.random() < 0.4:
            extra.append((b"tRNS", struct.pack(">H", int(g[rng.randrange(h), rng.randrange(w), 0]))))
        return write_png(path, g, 0, depth, rng, extra, interlace)
    if kind == "graya":
        return write_png(path, im[:, :, [0, 3]], 4, 8, rng, extra, interlace)
    wide = im * 256 + nr.integers(0, 256, im.shape)
    if kind == "rgba16":
        return write_png(path, wide, 6, 16, rng, extra, interlace)
    if kind == "rgb16":
        if rng.random() < 0.5:
            k = wide[0, 0, :3]
            extra.append((b"tRNS", struct.pack(">HHH", *(int(v) for v in k))))
        return write_png(path, wide[:, :, :3], 2, 16, rng, extra, interlace)
    return write_png(path, wide[:, :, :1], 0, 16, rng, extra, interlace)


def settings(rng):
    if rng.random() < 0.4:
        return "256,false,true,true,4,1.0,0.20"
    b = lambda p: "true" if rng.random() < p else "false"
    return ",".join([
        str(rng.choice([1, 2, 3, 4, 8, 16, 32, 100, 255, 256])),
        b(0.3), b(0.6), b(0.5),
        str(rng.choice([0, 1, 2, 4, 10, 100])),
        rng.choice(["0", "0.55", "0.8", "1.0", "1.2", "1.34", "5"]),
        rng.choice(["0", "0.1", "0.20", "0.5", "1", "5"]),
    ])


def main():
    out, seed, count = Path(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])
    out.mkdir(parents=True, exist_ok=True)
    rng = random.Random(seed)
    nr = np.random.default_rng(seed)
    cases = []
    source = Path(__file__).parent / "input.png"
    for i, s in enumerate(["256,false,true,true,4,1.0,0.20", "256,false,true,true,2,1.0,0.20", "8,true,false,false,0,1.0,0.20"]):
        shutil.copy(source, out / f"{i:04}.png")
        cases.append(f"{i:04} {s}")
    sizes = [(1, 1), (2, 1), (1, 7), (3, 3), (5, 5), (4, 9), (16, 16), (63, 20), (64, 64), (65, 33), (128, 127), (129, 40)]
    for i in range(len(cases), count):
        if rng.random() < 0.35:
            w, h = rng.choice(sizes)
        else:
            w, h = rng.randrange(8, 200), rng.randrange(8, 200)
        encode(out / f"{i:04}.png", picture(rng, nr, w, h), rng, nr)
        cases.append(f"{i:04} {settings(rng)}")
    (out / "cases.txt").write_text("\n".join(cases) + "\n", newline="\n")


main()
