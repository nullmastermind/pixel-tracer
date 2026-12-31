"""Lift smooth shapes out of a painting, logo or photo.

The contours are level sets of lightness (or of any field you pass), placed to a
fraction of a pixel, and each shape is filled with the linear gradient that fits
the source colours under it. A mask limits the lift to one part, which a trace of
the whole image cannot do: its paths run across many parts.

Needs numpy and opencv-python.
"""
import cv2
import numpy as np

DECIMALS = 1  # of path coordinates; kit.py raises it when the drawing is scaled up a lot


def f1(v):
    """a coordinate, without trailing zeros"""
    s = '%.*f' % (DECIMALS, v)
    s = s.rstrip('0').rstrip('.') if '.' in s else s
    return '0' if s == '-0' else s


def hexc(c):
    return '#%02x%02x%02x' % tuple(int(max(0, min(255, round(float(v))))) for v in c)


_k = np.exp(-.5 * (np.arange(-4, 5) / 1.1) ** 2)
_k /= _k.sum()


def level_paths(F, t, up, minarea):
    """Shapes of F > t as (outer, holes, raw contour), in source pixels.
    F is already enlarged `up` times; minarea is in source pixels."""
    P = np.pad(F, 2, mode='edge').astype(np.float32)
    P[0, :] = P[-1, :] = -1e3
    P[:, 0] = P[:, -1] = -1e3
    P[1, :] = P[2, :]
    P[-2, :] = P[-3, :]
    cs, h = cv2.findContours((P > t).astype(np.uint8), cv2.RETR_CCOMP, cv2.CHAIN_APPROX_NONE)
    if h is None:
        return []
    h = h[0]
    flat = P.clip(-50, 400)
    gx, gy = cv2.Sobel(flat, cv2.CV_32F, 1, 0, ksize=3) / 8, cv2.Sobel(flat, cv2.CV_32F, 0, 1, ksize=3) / 8

    def refine(c):
        """move each contour pixel along the gradient onto the level, then even it out"""
        x, y = c[:, 0, 0], c[:, 0, 1]
        k = (P[y, x] - t) / (gx[y, x] ** 2 + gy[y, x] ** 2 + 1e-3)
        dx, dy = -k * gx[y, x], -k * gy[y, x]
        n = np.maximum(1, np.hypot(dx, dy))
        q = np.stack([x + dx / n, y + dy / n], 1).astype(np.float64)
        if len(q) > 8:
            ring = np.concatenate([q[-4:], q, q[:4]])
            q = np.stack([np.convolve(ring[:, i], _k, 'valid') for i in (0, 1)], 1)
        return (q - 1.5) / up

    out = {}
    for i, c in enumerate(cs):
        if h[i][3] < 0 and len(c) >= 5 and cv2.contourArea(c) / up / up >= minarea:
            out[i] = (refine(c), [], c)
    for i, c in enumerate(cs):
        if h[i][3] in out and len(c) > 5 and cv2.contourArea(c) / up / up >= minarea * .8:
            out[h[i][3]][1].append(refine(c))
    return list(out.values())


def smooth_d(q, tol=.28):
    """closed point list -> compact cubic path that keeps its sharp corners"""
    a = cv2.approxPolyDP(q.astype(np.float32).reshape(-1, 1, 2), tol, True)[:, 0, :]
    n = len(a)
    if n < 3:
        return ''
    u, v = a - np.roll(a, 1, 0), np.roll(a, -1, 0) - a
    lu, lv = np.hypot(*u.T) + 1e-6, np.hypot(*v.T) + 1e-6
    k = np.clip(((u * v).sum(1) / lu / lv + .2) / .7, 0, 1)      # 0 at a sharp corner
    tan = u + v                                                 # the longer side sets the direction
    tan = tan / (np.hypot(*tan.T) + 1e-6)[:, None]
    r = np.round(a, DECIMALS)
    d, cur = ['M%s %s' % (f1(r[0][0]), f1(r[0][1]))], r[0]
    for i in range(n):
        j, L, s = (i + 1) % n, lv[i] / 3, ''
        for p in (a[i] + tan[i] * L * k[i], a[j] - tan[j] * L * k[j], r[j]):
            for z in (p[0] - cur[0], p[1] - cur[1]):
                w = f1(z)
                w = w[1:] if w.startswith('0.') else '-' + w[2:] if w.startswith('-0.') else w
                s += w if (not s or w[0] == '-') else ' ' + w
        d.append('c' + s)
        cur = r[j]
    return ''.join(d) + 'z'


class Lifter:
    """bgr: the source as OpenCV reads it. Gradients are appended to .defs."""

    def __init__(self, bgr, prefix='l'):
        self.src, self.defs, self.n, self.pre = bgr, [], 0, prefix

    def fill(self, ys, xs, img, flat=250):
        """the mean colour of these pixels, or the linear gradient through them when they vary"""
        c = img[ys, xs][:, ::-1].astype(np.float64)
        mean = c.mean(0)
        if len(xs) < flat:
            return hexc(mean)
        A = np.stack([np.ones(len(xs)), xs, ys], 1).astype(np.float64)
        co, *_ = np.linalg.lstsq(A, c, rcond=None)
        U, S, _ = np.linalg.svd(co[1:])
        d = U[:, 0]
        p = xs * d[0] + ys * d[1]
        lo, hi = np.percentile(p, 4), np.percentile(p, 96)
        if S[0] * (hi - lo) < 9:
            return hexc(mean)
        K = 5 if len(xs) > 3000 else 3
        bins = np.linspace(lo, hi, K)
        half, stops = (bins[1] - bins[0]) / 2, []
        for b in bins:
            s = np.abs(p - b) <= half * 1.05
            stops.append(c[s].mean(0) if s.sum() > 6 else mean)
        self.n += 1
        i, mx, my = f'{self.pre}{self.n}', xs.mean(), ys.mean()
        pm = mx * d[0] + my * d[1]
        ends = [f1(v) for q in (lo, hi) for v in (mx + (q - pm) * d[0], my + (q - pm) * d[1])]
        self.defs.append('<linearGradient id="%s" gradientUnits="userSpaceOnUse" x1="%s" y1="%s" x2="%s" y2="%s">' % (i, *ends) +
                         ''.join(f'<stop offset="{k/(K-1):g}" stop-color="{hexc(s)}"/>' for k, s in enumerate(stops)) + '</linearGradient>')
        return f'url(#{i})'

    def lift(self, box, levels, up=4, blur=.7, tol=.22, minarea=3, img=None, base=True, mask=None, field=None, flat=250):
        """Shapes brighter than each level, stacked dark to light, as <path> elements.

        box     (x, y, w, h) in source pixels
        levels  ascending thresholds on the field, 0 to 255; steps of 3 look smooth, 6 look painted
        blur    raise it for soft areas (sky), lower it for crisp ones (relief)
        tol     path tolerance in pixels; minarea drops specks. Both drive the file size
        img     colours to use instead of the source, e.g. with foreground painted out
        mask    bool image: the lift stays inside it
        field   float image to take level sets of, instead of the lightness of img
        base    first cover the box with the darkest tone (without a mask)
        flat    shapes of fewer pixels than this get one colour
        """
        x, y, w, h = box
        img = self.src if img is None else img
        L = cv2.cvtColor(img[y:y+h, x:x+w], cv2.COLOR_BGR2LAB)[:, :, 0] if field is None else field[y:y+h, x:x+w]
        L = L.astype(np.float32)
        F = cv2.resize(cv2.GaussianBlur(L, (0, 0), blur) if blur else L, (w * up, h * up), interpolation=cv2.INTER_CUBIC)
        if mask is not None:
            M = cv2.resize(mask[y:y+h, x:x+w].astype(np.float32), (w * up, h * up), interpolation=cv2.INTER_LINEAR)
            F = np.minimum(F, (cv2.GaussianBlur(M, (0, 0), up * .5) - .5) * 400 + np.float32(levels[0]))
        out = []
        if base and mask is None:
            yy, xx = np.nonzero(L <= levels[min(1, len(levels) - 1)])
            if len(xx) < 20:
                yy, xx = np.nonzero(np.ones((h, w), bool))
            out.append(f'<path fill="{self.fill(yy + y, xx + x, img)}" d="M{x} {y}h{w}v{h}h-{w}z"/>')
        for t, nx in zip(levels, [*levels[1:], 1e9]):
            band = (L > t) & (L <= nx)
            for o, holes, c in level_paths(F, t, up, minarea):
                bx, by, bw, bh = cv2.boundingRect(c)
                x0, y0 = max(0, (bx - 2) // up), max(0, (by - 2) // up)
                x1, y1 = min(w, (bx + bw) // up + 1), min(h, (by + bh) // up + 1)
                m = np.zeros((y1 - y0, x1 - x0), np.uint8)
                cv2.drawContours(m, [((c - 2) / up - [x0, y0]).round().astype(np.int32)], -1, 1, -1)
                sel = (m > 0) & band[y0:y1, x0:x1]
                if mask is not None:
                    sel &= mask[y+y0:y+y1, x+x0:x+x1]
                ys, xs = np.nonzero(sel)
                if len(xs) < 3:
                    ys, xs = np.nonzero(m)
                    if not len(xs):
                        ys, xs = np.array([0]), np.array([0])
                fill = self.fill(ys + y + y0, xs + x + x0, img, flat)
                d = ''.join(smooth_d(q + [x, y], tol) for q in (o, *holes))
                if d:
                    out.append(f'<path fill="{fill}" d="{d}"/>')
        return ''.join(out)
