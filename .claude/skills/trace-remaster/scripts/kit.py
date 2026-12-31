"""Drawing helpers for a remaster. Use `from kit import *` in the modules that build.py runs.

All coordinates are source pixels. Points are (x, y) tuples, colours '#rrggbb', and
gradient stops (offset, colour) or (offset, (colour, opacity)). Helpers that draw
return SVG text; gradients and clip paths go to `defs` by themselves.

    SRC, H, W     the source as a BGR array, and its size
    R             seeded random generator; draw all randomness from it
    LF            Lifter on the source: LF.lift(box, levels, mask=pmask(polygon)), see lift.py
"""
import math
import os
import random

import cv2
import numpy as np

import lift
from lift import Lifter, f1, hexc, level_paths, smooth_d

if 'REMASTER_SOURCE' not in os.environ:
    raise SystemExit('kit.py: run the modules through build.py, which names the source image')
SRC = cv2.imdecode(np.fromfile(os.environ['REMASTER_SOURCE'], np.uint8), cv2.IMREAD_COLOR)
if SRC is None:
    raise SystemExit(f"kit.py: cannot read {os.environ['REMASTER_SOURCE']}")
H, W = SRC.shape[:2]
lift.DECIMALS = 1 if float(os.environ.get('REMASTER_SCALE', 1)) <= 4 else 2
R = random.Random()
defs, _cache, _ids = [], {}, {'prefix': '', 'n': 0}
LF = Lifter(SRC)
LF.defs = defs


def begin(module):
    """called by build.py before each module: own ids, own seed, nothing left over from another one"""
    defs.clear()
    _cache.clear()
    _ids.update(prefix=module + '-', n=0)
    LF.pre, LF.n = module + '-l', 0
    R.seed(module)


def uid(kind='i'):
    _ids['n'] += 1
    return f"{_ids['prefix']}{kind}{_ids['n']}"


# ---- colour
def rgb(h): return np.array([int(h[i:i+2], 16) for i in (1, 3, 5)], float)
def mix(a, b, t): return hexc(rgb(a) * (1 - t) + rgb(b) * t)
def C(x, y, r=2, gain=1.0):
    """median source colour round a point"""
    x, y = min(W - 1, max(0, round(x))), min(H - 1, max(0, round(y)))
    return hexc(np.median(SRC[max(0, y-r):y+r+1, max(0, x-r):x+r+1].reshape(-1, 3), 0)[::-1] * gain)


# ---- paint
def _stops(st):
    return ''.join('<stop offset="%g" stop-color="%s"%s/>' % (o, c[0] if isinstance(c, tuple) else c, ' stop-opacity="%g"' % c[1] if isinstance(c, tuple) else '') for o, c in st)
def _paint(tag, attrs, st):
    key = (tag, attrs, tuple(st))
    if key not in _cache:
        i = uid('g')
        _cache[key] = f'url(#{i})'
        defs.append(f'<{tag} id="{i}"{attrs}>{_stops(st)}</{tag}>')
    return _cache[key]
def lin(st, a, b):
    """linear gradient from point a to point b"""
    return _paint('linearGradient', f' gradientUnits="userSpaceOnUse" x1="{f1(a[0])}" y1="{f1(a[1])}" x2="{f1(b[0])}" y2="{f1(b[1])}"', st)
def boxlin(st, x1=0, y1=0, x2=0, y2=1):
    """linear gradient across the bounding box of whatever it fills"""
    return _paint('linearGradient', f' x1="{x1}" y1="{y1}" x2="{x2}" y2="{y2}"', st)
def rad(st, c=None, r=None, focus=None, tr=''):
    """radial gradient round point c, or across the bounding box"""
    a = f' gradientUnits="userSpaceOnUse" cx="{f1(c[0])}" cy="{f1(c[1])}" r="{f1(r)}"' if c else ''
    a += f' fx="{f1(focus[0])}" fy="{f1(focus[1])}"' if focus else ''
    return _paint('radialGradient', a + (f' gradientTransform="{tr}"' if tr else ''), st)


# ---- elements
def f(d, fill, op=None): return f'<path fill="{fill}"' + (f' opacity="{op:g}"' if op else '') + f' d="{d}"/>'
def s(d, col, w, op=None, cap='round', dash=None):
    return f'<path fill="none" stroke="{col}" stroke-width="{w:g}"' + (f' stroke-linecap="{cap}" stroke-linejoin="round"' if cap else '') + (f' stroke-dasharray="{dash}"' if dash else '') + (f' opacity="{op:g}"' if op else '') + f' d="{d}"/>'
def g(id, *body, tr=None, op=None): return f'<g id="{id}"' + (f' transform="{tr}"' if tr else '') + (f' opacity="{op:g}"' if op else '') + '>' + ''.join(body) + '</g>'
def ell(cx, cy, rx, ry=None, fill='#000', op=None):
    return f'<ellipse cx="{f1(cx)}" cy="{f1(cy)}" rx="{f1(rx)}" ry="{f1(ry if ry is not None else rx)}" fill="{fill}"' + (f' opacity="{op:g}"' if op else '') + '/>'
def clip(d, *body, id=None):
    """body, cut off outside path d"""
    i = id or uid('c')
    defs.append(f'<clipPath id="{i}"><path d="{d}"/></clipPath>')
    return f'<g clip-path="url(#{i})">' + ''.join(body) + '</g>'
def glow(cx, cy, rx, ry, col, op=.6):
    """soft light or shadow, eased so that no edge shows"""
    return ell(cx, cy, rx, ry, rad([(0, (col, op)), (.25, (col, round(op*.72, 3))), (.5, (col, round(op*.36, 3))), (.75, (col, round(op*.1, 3))), (1, (col, 0))]))


# ---- path data
def px(p): return f1(p[0]) + ' ' + f1(p[1])
def poly(p, close=True): return 'M' + 'L'.join(px(q) for q in p) + ('Z' if close else '')
def ering(cx, cy, rx, ry): return f'M{f1(cx-rx)} {f1(cy)}A{f1(rx)} {f1(ry)} 0 1 1 {f1(cx+rx)} {f1(cy)}A{f1(rx)} {f1(ry)} 0 1 1 {f1(cx-rx)} {f1(cy)}Z'
def _around(p, i, close): return [p[j % len(p)] if close else p[max(0, min(len(p) - 1, j))] for j in range(i - 1, i + 3)]
def curve(p, close=False, k=1/6):
    """smooth path through points"""
    d = 'M' + px(p[0])
    for i in range(len(p) if close else len(p) - 1):
        a, b, c, e = _around(p, i, close)
        d += 'C' + px((b[0] + (c[0]-a[0]) * k, b[1] + (c[1]-a[1]) * k)) + ' ' + px((c[0] - (e[0]-b[0]) * k, c[1] - (e[1]-b[1]) * k)) + ' ' + px(c)
    return d + ('Z' if close else '')
def ribbon(p, w0, w1, off=0.0, frac=None):
    """band along points p, w0 wide at the start and w1 at the end. off moves it sideways
    in half widths and frac narrows it: stack a few to shade a round pole or tile"""
    n, A, B = len(p), [], []
    for i, q in enumerate(p):
        a, b = p[max(0, i-1)], p[min(n-1, i+1)]
        dx, dy = b[0]-a[0], b[1]-a[1]
        m = math.hypot(dx, dy) or 1
        w = (w0 + (w1-w0) * (i / (n-1))) / 2
        h, o = w * (frac or 1), w * off
        A.append((q[0] + -dy/m * (o + h), q[1] + dx/m * (o + h)))
        B.append((q[0] + -dy/m * (o - h), q[1] + dx/m * (o - h)))
    return curve(A) + 'L' + curve(B[::-1])[1:] + 'Z'


# ---- points
def lerp(a, b, t): return (a[0] + (b[0]-a[0]) * t, a[1] + (b[1]-a[1]) * t)
def bez(a, c, b, t): return lerp(lerp(a, c, t), lerp(c, b, t), t)
def dense(p, n=24, close=False):
    """points along the curve that curve() draws, n per span"""
    out = []
    for i in range(len(p) if close else len(p) - 1):
        a, b, c, e = _around(p, i, close)
        c1, c2 = (b[0] + (c[0]-a[0]) / 6, b[1] + (c[1]-a[1]) / 6), (c[0] - (e[0]-b[0]) / 6, c[1] - (e[1]-b[1]) / 6)
        for k in range(n):
            t = k / n
            u = 1 - t
            out.append(tuple(u*u*u*b[z] + 3*u*u*t*c1[z] + 3*u*t*t*c2[z] + t*t*t*c[z] for z in (0, 1)))
    return out if close else [*out, tuple(p[-1])]
def pmask(*polys):
    """bool image that is true inside the polygons"""
    m = np.zeros((H, W), np.uint8)
    for p in polys:
        cv2.fillPoly(m, [np.round(np.array(p, float)).astype(np.int32)], 1)
    return m > 0
def inside(p, x, y): return cv2.pointPolygonTest(np.array(p, np.float32).reshape(-1, 1, 2), (float(x), float(y)), False) >= 0
def scatter(p, n):
    """n random points inside a polygon"""
    xs, ys, out, k = [q[0] for q in p], [q[1] for q in p], [], 0
    while len(out) < n and k < n * 40:
        k += 1
        x, y = R.uniform(min(xs), max(xs)), R.uniform(min(ys), max(ys))
        if inside(p, x, y):
            out.append((x, y))
    return out
def specks(pts, r, col, op, sq=.6):
    """grain: one small pebble shape per point, radius from the range r"""
    d = ''
    for x, y in pts:
        a = R.uniform(*r)
        b = a * sq
        d += f'M{f1(x-a)} {f1(y)}q{f1(a*.3)} {f1(-b*1.3)} {f1(a)} {f1(-b)}t{f1(a)} {f1(b)}q{f1(-a*.4)} {f1(b)} {f1(-a)} {f1(b*.8)}t{f1(-a)} {f1(-b*.8)}z'
    return f(d, col, op)
