"""Write simpler variants of one failing case: which of them still fail tells where the fault is.

python variants.py <image.png> <settings> <new dir>
    settings as in selection-trace: scans,smooth,stack,background,speckles,corners,optimize

Creates <dir>/<variant>.png and <dir>/cases.txt, as probe/reference.sh and probe/compare.py expect.
"""
import struct
import sys
import zlib
from pathlib import Path

import numpy as np
from PIL import Image


def chunks(data):
    at = 8
    while at + 12 <= len(data):
        size = struct.unpack(">I", data[at : at + 4])[0]
        yield data[at + 4 : at + 8], data[at + 8 : at + 8 + size], data[at : at + 12 + size]
        at += 12 + size


def chunk(kind, body):
    return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))


def encode(pixels, density):
    h, w, channels = pixels.shape
    rows = np.concatenate([np.zeros((h, 1), np.uint8), pixels.reshape(h, -1)], 1).tobytes()
    data = zlib.compress(rows)
    out = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, {3: 2, 4: 6}[channels], 0, 0, 0))
    out += density
    for i in range(0, len(data), 1 << 16):
        out += chunk(b"IDAT", data[i : i + (1 << 16)])
    return out + chunk(b"IEND", b"")


def rgba(path, depth):
    im = Image.open(path)
    key = im.info.get("transparency")
    if im.mode in ("P", "LA", "RGBA") or key is None and not im.mode.startswith("I"):
        return np.asarray(im.convert("RGBA"))
    # A transparent color. Pillow gets this wrong for depths other than 8.
    if im.mode.startswith("I"):  # 16-bit gray, of which the high byte counts
        wide = np.asarray(im).astype(np.uint16)
        color = np.dstack([wide >> 8] * 3)
        clear = np.zeros(wide.shape, bool) if key is None else wide == key
    else:
        color = np.asarray(im.convert("RGB"))
        scale = (lambda v: v >> 8) if depth == 16 else (lambda v: v * 255 // (2**depth - 1))
        clear = (color == [scale(v) for v in (key if isinstance(key, tuple) else [key] * 3)]).all(2)
    return np.dstack([color, np.where(clear, 0, 255)]).astype(np.uint8)


def main():
    source, settings, out = Path(sys.argv[1]), sys.argv[2].split(","), Path(sys.argv[3])
    if len(settings) != 7:
        sys.exit("settings: 7 values are needed")
    out.mkdir(parents=True)
    data = source.read_bytes()
    parts = list(chunks(data))
    density = b"".join(whole for kind, _, whole in parts if kind == b"pHYs")
    pixels = rgba(source, data[24])
    h, w, _ = pixels.shape
    cases = []

    def case(name, png, changed=settings):
        (out / f"{name}.png").write_bytes(png)
        cases.append(f"{name} {','.join(changed)}")

    case("original", data)
    # The file
    if density:
        case("no-density", data[:8] + b"".join(whole for kind, _, whole in parts if kind != b"pHYs"))
    case("rgba8", encode(pixels, density))
    if (pixels[:, :, 3] != 255).any():
        alpha = pixels[:, :, 3:].astype(int)
        case("opaque", encode((pixels[:, :, :3].astype(int) * alpha // 256 + 255 - alpha).clip(0, 255).astype(np.uint8), density))
    # The settings, one at a time
    for i, name, values in [
        (0, "scans", ["1", "2", "16", "256"]),
        (1, "smooth", ["false", "true"]),
        (2, "stack", ["false", "true"]),
        (3, "background", ["false", "true"]),
        (4, "speckles", ["0"]),
        (5, "corners", ["0"]),
        (6, "optimize", ["0"]),
    ]:
        for value in values:
            if value != settings[i].strip():
                case(f"{name}-{value}", data, settings[:i] + [value] + settings[i + 1 :])
    # The size
    if w > 1 or h > 1:
        x, y = (w + 1) // 2, (h + 1) // 2
        for name, part in [("nw", pixels[:y, :x]), ("ne", pixels[:y, x:]), ("sw", pixels[y:, :x]), ("se", pixels[y:, x:])]:
            if part.size:
                case(f"crop-{name}", encode(part, density))
    (out / "cases.txt").write_text("\n".join(cases) + "\n", newline="\n")
    print(f"{len(cases)} cases in {out}")


main()
