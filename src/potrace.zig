//! Port of potrace 1.16 (Peter Selinger, GPL-2.0-or-later): bitmap -> tree of
//! smooth closed curves. The order of the floating point operations is kept
//! exactly as in the C sources, so results are bit-identical to libpotrace.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Params = struct {
    turdsize: i32 = 2,
    alphamax: f64 = 1.0,
    opticurve: bool = true,
    opttolerance: f64 = 0.2,
};

/// One bit per pixel; bit `x & 63` of word `x / 64` (least significant first).
/// Bits past the width must be zero.
pub const Bitmap = struct {
    w: i32,
    h: i32,
    /// Words per row.
    dy: usize,
    map: []u64,

    pub fn wordsPerRow(w: usize) usize {
        return (w + 63) / 64;
    }

    pub fn init(gpa: Allocator, w: usize, h: usize) !Bitmap {
        const dy = wordsPerRow(w);
        const map = try gpa.alloc(u64, dy * h);
        @memset(map, 0);
        return .{ .w = @intCast(w), .h = @intCast(h), .dy = dy, .map = map };
    }

    pub fn deinit(bm: Bitmap, gpa: Allocator) void {
        gpa.free(bm.map);
    }

    inline fn row(bm: Bitmap, y: i32) []u64 {
        return bm.map[@as(usize, @intCast(y)) * bm.dy ..][0..bm.dy];
    }

    pub inline fn get(bm: Bitmap, x: i32, y: i32) bool {
        if (x < 0 or x >= bm.w or y < 0 or y >= bm.h) return false;
        const ux: u32 = @intCast(x);
        const word = bm.map[@as(usize, @intCast(y)) * bm.dy + (ux >> 6)];
        return (word >> @as(u6, @truncate(ux))) & 1 != 0;
    }

    pub fn set(bm: Bitmap, x: i32, y: i32) void {
        const ux: u32 = @intCast(x);
        bm.map[@as(usize, @intCast(y)) * bm.dy + (ux >> 6)] |= @as(u64, 1) << @as(u6, @truncate(ux));
    }
};

pub const Point = struct { x: i32, y: i32 };
pub const DPoint = struct { x: f64, y: f64 };

pub const Tag = enum { curveto, corner };

pub const Curve = struct {
    tag: []Tag = &.{},
    c: [][3]DPoint = &.{},
    vertex: []DPoint = &.{},
    alpha: []f64 = &.{},

    fn init(arena: Allocator, n: usize) !Curve {
        const curve: Curve = .{
            .tag = try arena.alloc(Tag, n),
            .c = try arena.alloc([3]DPoint, n),
            .vertex = try arena.alloc(DPoint, n),
            .alpha = try arena.alloc(f64, n),
        };
        @memset(curve.c, @splat(.{ .x = 0, .y = 0 }));
        return curve;
    }
};

pub const Path = struct {
    pt: []Point,
    positive: bool,
    curve: Curve = .{},
    next: ?*Path = null,
    childlist: ?*Path = null,
    sibling: ?*Path = null,
};

/// Trace `bm`, which is used as scratch space and destroyed. The result lives
/// in `arena`; `scratch` only holds temporaries.
/// Returns the first top-level path (follow `sibling` and `childlist`).
pub fn trace(arena: Allocator, scratch: *std.heap.ArenaAllocator, bm: Bitmap, params: Params) !?*Path {
    const plist = try bitmapToPathList(arena, bm, params) orelse return null;
    // `next` is consumed when the tree is built, so do the curves first.
    var it: ?*Path = plist;
    while (it) |p| : (it = p.next) {
        _ = scratch.reset(.retain_capacity);
        p.curve = try processPath(arena, scratch.allocator(), p, params);
    }
    pathListToTree(plist, bm);
    return plist;
}

// ---------------------------------------------------------------------------
// decompose.c

/// Majority value of the bitmap at intersection (x,y).
fn majority(bm: Bitmap, x: i32, y: i32) bool {
    var i: i32 = 2;
    while (i < 5) : (i += 1) {
        var ct: i32 = 0;
        var a: i32 = -i + 1;
        while (a <= i - 1) : (a += 1) {
            ct += if (bm.get(x + a, y + i - 1)) 1 else -1;
            ct += if (bm.get(x + i - 1, y + a - 1)) 1 else -1;
            ct += if (bm.get(x + a - 1, y - i)) 1 else -1;
            ct += if (bm.get(x - i, y + a)) 1 else -1;
        }
        if (ct > 0) return true;
        if (ct < 0) return false;
    }
    return false;
}

/// Invert the bits between x and xa in line y; xa is a multiple of 64.
inline fn xorToRef(bm: Bitmap, x: i32, y: i32, xa: i32) void {
    const row = bm.row(y);
    const ux: u32 = @intCast(x);
    const hi: usize = ux >> 6;
    const lo: u6 = @truncate(ux);
    const a: usize = @as(u32, @intCast(xa)) >> 6;
    if (hi < a) {
        for (row[hi..a]) |*w| w.* ^= ~@as(u64, 0);
    } else {
        for (row[a..hi]) |*w| w.* ^= ~@as(u64, 0);
    }
    if (lo != 0) row[hi] ^= (@as(u64, 1) << lo) - 1;
}

/// Xor the bitmap with the interior of a path.
fn xorPath(bm: Bitmap, pt: []const Point) void {
    var y1 = pt[pt.len - 1].y;
    const xa = pt[0].x & ~@as(i32, 63);
    for (pt) |p| {
        if (p.y != y1) {
            xorToRef(bm, p.x, @min(p.y, y1), xa);
            y1 = p.y;
        }
    }
}

const BBox = struct { x0: i32, x1: i32, y0: i32, y1: i32 };

fn pathBBox(pt: []const Point) BBox {
    var b: BBox = .{ .x0 = std.math.maxInt(i32), .x1 = 0, .y0 = std.math.maxInt(i32), .y1 = 0 };
    for (pt) |p| {
        b.x0 = @min(b.x0, p.x);
        b.x1 = @max(b.x1, p.x);
        b.y0 = @min(b.y0, p.y);
        b.y1 = @max(b.y1, p.y);
    }
    return b;
}

fn clearBBox(bm: Bitmap, b: BBox) void {
    const imin: usize = @as(u32, @intCast(b.x0)) / 64;
    const imax: usize = (@as(u32, @intCast(b.x1)) + 63) / 64;
    var y = b.y0;
    while (y < b.y1) : (y += 1) @memset(bm.row(y)[imin..imax], 0);
}

/// Walk around the component starting at (x0,y0), an upper left corner, using
/// the "minority" turn policy. Fills `pts`, returns the enclosed area.
fn findPath(gpa: Allocator, pts: *std.ArrayList(Point), bm: Bitmap, x0: i32, y0: i32) !u64 {
    var x = x0;
    var y = y0;
    var dirx: i32 = 0;
    var diry: i32 = -1;
    var area: i64 = 0;
    pts.clearRetainingCapacity();
    while (true) {
        try pts.append(gpa, .{ .x = x, .y = y });
        x += dirx;
        y += diry;
        area += @as(i64, x) * diry;
        if (x == x0 and y == y0) break;

        const c = bm.get(x + @divTrunc(dirx + diry - 1, 2), y + @divTrunc(diry - dirx - 1, 2));
        const d = bm.get(x + @divTrunc(dirx - diry - 1, 2), y + @divTrunc(diry + dirx - 1, 2));
        const right = if (c and !d) !majority(bm, x, y) else c;
        if (right) {
            const tmp = dirx;
            dirx = diry;
            diry = -tmp;
        } else if (!d or c) {
            const tmp = dirx;
            dirx = -diry;
            diry = tmp;
        }
    }
    return @bitCast(area);
}

fn bitmapToPathList(arena: Allocator, bm: Bitmap, params: Params) !?*Path {
    // Keep the original for the sign lookups; `bm` is consumed.
    const orig: Bitmap = .{ .w = bm.w, .h = bm.h, .dy = bm.dy, .map = try arena.dupe(u64, bm.map) };
    var list: ?*Path = null;
    var hook = &list;
    var pts: std.ArrayList(Point) = .empty;

    var x: i32 = 0;
    var y: i32 = bm.h - 1;
    find: while (y >= 0) {
        // Next set pixel, left to right, then top (high y) down.
        var i: usize = @as(u32, @intCast(x)) >> 6;
        while (true) {
            const row = bm.row(y);
            while (i < row.len) : (i += 1) {
                if (row[i] != 0) {
                    x = @intCast(i * 64 + @ctz(row[i]));
                    break;
                }
            } else {
                i = 0;
                y -= 1;
                if (y < 0) break :find;
                continue;
            }
            break;
        }

        const area = try findPath(arena, &pts, bm, x, y + 1);
        xorPath(bm, pts.items);
        const clipped: i64 = @intCast(@min(area, std.math.maxInt(i32)));
        if (clipped > params.turdsize) {
            const p = try arena.create(Path);
            p.* = .{ .pt = try arena.dupe(Point, pts.items), .positive = orig.get(x, y) };
            hook.* = p;
            hook = &p.next;
        }
    }
    return list;
}

inline fn insertBeforeHook(p: *Path, hook: *?*Path) *?*Path {
    p.next = hook.*;
    hook.* = p;
    return &p.next;
}

/// Order the paths by "insideness". `bm` must be blank, which it is after
/// `bitmapToPathList`. Only `sibling` and `childlist` are meaningful after.
fn pathListToTree(plist: *Path, bm: Bitmap) void {
    var it: ?*Path = plist;
    while (it) |p| : (it = p.next) {
        p.sibling = p.next;
        p.childlist = null;
    }

    var heap: ?*Path = plist;
    while (heap) |head| {
        heap = head.childlist;
        head.childlist = null;
        var cur = head.next;
        head.next = null;

        if (cur != null) {
            xorPath(bm, head.pt);
            const bbox = pathBBox(head.pt);
            var hook_in = &head.childlist;
            var hook_out = &head.next;
            while (cur) |p| {
                cur = p.next;
                p.next = null;
                if (p.pt[0].y <= bbox.y0) {
                    hook_out = insertBeforeHook(p, hook_out);
                    hook_out.* = cur;
                    break;
                }
                if (bm.get(p.pt[0].x, p.pt[0].y - 1)) {
                    hook_in = insertBeforeHook(p, hook_in);
                } else {
                    hook_out = insertBeforeHook(p, hook_out);
                }
            }
            clearBBox(bm, bbox);
        }

        if (head.next) |n| {
            n.childlist = heap;
            heap = n;
        }
        if (head.childlist) |c| {
            c.childlist = heap;
            heap = c;
        }
    }

    it = plist;
    while (it) |p| {
        const following = p.sibling;
        p.sibling = p.next;
        it = following;
    }
}

// ---------------------------------------------------------------------------
// auxiliary.h

inline fn mod(a: anytype, n: i32) i32 {
    const v: i32 = @intCast(a);
    return if (v >= n) @rem(v, n) else if (v >= 0) v else n - 1 - @rem(-1 - v, n);
}

/// `mod` for non-negative numbers below 2n.
inline fn wrap(a: usize, n: usize) usize {
    return if (a >= n) a - n else a;
}

inline fn floorDiv(a: i64, n: i64) i64 {
    return @divFloor(a, n);
}

inline fn sign(x: anytype) i32 {
    return if (x > 0) 1 else if (x < 0) -1 else 0;
}

inline fn sq(x: f64) f64 {
    return x * x;
}

inline fn interval(lambda: f64, a: DPoint, b: DPoint) DPoint {
    return .{ .x = a.x + lambda * (b.x - a.x), .y = a.y + lambda * (b.y - a.y) };
}

/// Integer coordinate to double.
inline fn dbl(x: anytype) f64 {
    return @floatFromInt(x);
}

// ---------------------------------------------------------------------------
// trace.c

const cos179: f64 = -0.999847695156;

inline fn dpara(p0: DPoint, p1: DPoint, p2: DPoint) f64 {
    const x1 = p1.x - p0.x;
    const y1 = p1.y - p0.y;
    const x2 = p2.x - p0.x;
    const y2 = p2.y - p0.y;
    return x1 * y2 - x2 * y1;
}

inline fn ddenom(p0: DPoint, p2: DPoint) f64 {
    const ry = dbl(sign(p2.x - p0.x));
    const rx = dbl(-sign(p2.y - p0.y));
    return ry * (p2.x - p0.x) - rx * (p2.y - p0.y);
}

inline fn cprod(p0: DPoint, p1: DPoint, p2: DPoint, p3: DPoint) f64 {
    const x1 = p1.x - p0.x;
    const y1 = p1.y - p0.y;
    const x2 = p3.x - p2.x;
    const y2 = p3.y - p2.y;
    return x1 * y2 - x2 * y1;
}

inline fn iprod(p0: DPoint, p1: DPoint, p2: DPoint) f64 {
    const x1 = p1.x - p0.x;
    const y1 = p1.y - p0.y;
    const x2 = p2.x - p0.x;
    const y2 = p2.y - p0.y;
    return x1 * x2 + y1 * y2;
}

inline fn iprod1(p0: DPoint, p1: DPoint, p2: DPoint, p3: DPoint) f64 {
    const x1 = p1.x - p0.x;
    const y1 = p1.y - p0.y;
    const x2 = p3.x - p2.x;
    const y2 = p3.y - p2.y;
    return x1 * x2 + y1 * y2;
}

inline fn ddist(p: DPoint, q: DPoint) f64 {
    return @sqrt(sq(p.x - q.x) + sq(p.y - q.y));
}

inline fn bezier(t: f64, p0: DPoint, p1: DPoint, p2: DPoint, p3: DPoint) DPoint {
    const s = 1 - t;
    return .{
        .x = s * s * s * p0.x + 3 * (s * s * t) * p1.x + 3 * (t * t * s) * p2.x + t * t * t * p3.x,
        .y = s * s * s * p0.y + 3 * (s * s * t) * p1.y + 3 * (t * t * s) * p2.y + t * t * t * p3.y,
    };
}

/// The t in [0..1] where the convex bezier p0..p3 is tangent to q1-q0, or -1.
fn tangent(p0: DPoint, p1: DPoint, p2: DPoint, p3: DPoint, q0: DPoint, q1: DPoint) f64 {
    const ca = cprod(p0, p1, q0, q1);
    const cb = cprod(p1, p2, q0, q1);
    const cc = cprod(p2, p3, q0, q1);

    const a = ca - 2 * cb + cc;
    const b = -2 * ca + 2 * cb;
    const c = ca;
    const d = b * b - 4 * a * c;
    if (a == 0 or d < 0) return -1.0;

    const s = @sqrt(d);
    const r1 = (-b + s) / (2 * a);
    const r2 = (-b - s) / (2 * a);
    if (r1 >= 0 and r1 <= 1) return r1;
    if (r2 >= 0 and r2 <= 1) return r2;
    return -1.0;
}

const Sums = struct { x: f64, y: f64, x2: f64, xy: f64, y2: f64 };

/// 1 if a <= b < c < a in a cyclic sense.
inline fn cyclic(a: i32, b: i32, c: i32) bool {
    return if (a <= c) (a <= b and b < c) else (a <= b or b < c);
}

fn processPath(arena: Allocator, tmp: Allocator, p: *const Path, params: Params) !Curve {
    const sums = try calcSums(tmp, p.pt);
    const lon = try calcLon(tmp, p.pt);
    const po = try bestPolygon(tmp, p.pt, lon, sums);
    const curve = try adjustVertices(arena, tmp, p.pt, po, sums);
    if (!p.positive) std.mem.reverse(DPoint, curve.vertex);
    smooth(curve, params.alphamax);
    if (!params.opticurve) return curve;
    return optiCurve(arena, tmp, curve, params.opttolerance);
}

fn calcSums(tmp: Allocator, pt: []const Point) ![]Sums {
    const sums = try tmp.alloc(Sums, pt.len + 1);
    sums[0] = .{ .x = 0, .y = 0, .x2 = 0, .xy = 0, .y2 = 0 };
    for (pt, 0..) |p, i| {
        const x = dbl(p.x - pt[0].x);
        const y = dbl(p.y - pt[0].y);
        const s = sums[i];
        sums[i + 1] = .{
            .x = s.x + x,
            .y = s.y + y,
            .x2 = s.x2 + x * x,
            .xy = s.xy + x * y,
            .y2 = s.y2 + y * y,
        };
    }
    return sums;
}

const IVec = struct {
    x: i64,
    y: i64,

    inline fn cross(a: IVec, b: IVec) i64 {
        return a.x * b.y - a.y * b.x;
    }
};

/// Stage 1: lon[i] is the furthest index reachable from i by a straight line.
fn calcLon(tmp: Allocator, pt: []const Point) ![]i32 {
    const n: i32 = @intCast(pt.len);
    const pivk = try tmp.alloc(i32, pt.len);
    const nc = try tmp.alloc(i32, pt.len);
    const lon = try tmp.alloc(i32, pt.len);

    // Next corner: furthest point connected by a horizontal/vertical segment.
    {
        var k: usize = 0;
        var i = pt.len;
        while (i > 0) {
            i -= 1;
            if (pt[i].x != pt[k].x and pt[i].y != pt[k].y) k = i + 1;
            nc[i] = @intCast(k);
        }
    }

    // pivk[i]: furthest k such that all i<j<k lie on a line connecting i,k.
    var iu = pt.len;
    outer: while (iu > 0) {
        iu -= 1;
        const i: i32 = @intCast(iu);
        const pi = pt[iu];
        var seen: u4 = 0;
        {
            const q = pt[wrap(iu + 1, pt.len)];
            seen |= dirBit(q.x - pi.x, q.y - pi.y);
        }
        var c0: IVec = .{ .x = 0, .y = 0 };
        var c1: IVec = .{ .x = 0, .y = 0 };
        var k = nc[iu];
        var k1 = i;
        while (true) {
            const pk = pt[@intCast(k)];
            const pk1 = pt[@intCast(k1)];
            seen |= dirBit(sign(pk.x - pk1.x), sign(pk.y - pk1.y));
            if (seen == 0b1111) {
                pivk[iu] = k1;
                continue :outer;
            }
            const cur: IVec = .{ .x = pk.x - pi.x, .y = pk.y - pi.y };
            if (c0.cross(cur) < 0 or c1.cross(cur) > 0) break;

            if (@abs(cur.x) > 1 or @abs(cur.y) > 1) {
                var off: IVec = .{
                    .x = cur.x + @as(i64, if (cur.y >= 0 and (cur.y > 0 or cur.x < 0)) 1 else -1),
                    .y = cur.y + @as(i64, if (cur.x <= 0 and (cur.x < 0 or cur.y < 0)) 1 else -1),
                };
                if (c0.cross(off) >= 0) c0 = off;
                off = .{
                    .x = cur.x + @as(i64, if (cur.y <= 0 and (cur.y < 0 or cur.x < 0)) 1 else -1),
                    .y = cur.y + @as(i64, if (cur.x >= 0 and (cur.x > 0 or cur.y < 0)) 1 else -1),
                };
                if (c1.cross(off) <= 0) c1 = off;
            }
            k1 = k;
            k = nc[@intCast(k1)];
            if (!cyclic(k, i, k1)) break;
        }
        // k1 was the last corner satisfying the constraint, k the first one
        // violating it: find the last good point along k1..k.
        const pk = pt[@intCast(k)];
        const pk1 = pt[@intCast(k1)];
        const dk: IVec = .{ .x = sign(pk.x - pk1.x), .y = sign(pk.y - pk1.y) };
        const cur: IVec = .{ .x = pk1.x - pi.x, .y = pk1.y - pi.y };
        const a = c0.cross(cur);
        const b = c0.cross(dk);
        const c = c1.cross(cur);
        const d = c1.cross(dk);
        var j: i64 = 10000000;
        if (b < 0) j = floorDiv(a, -b);
        if (d > 0) j = @min(j, floorDiv(-c, d));
        pivk[iu] = mod(k1 + j, n);
    }

    var j = pivk[pt.len - 1];
    lon[pt.len - 1] = j;
    iu = pt.len - 1;
    while (iu > 0) {
        iu -= 1;
        if (cyclic(@intCast(iu + 1), pivk[iu], j)) j = pivk[iu];
        lon[iu] = j;
    }
    iu = pt.len - 1;
    while (cyclic(@intCast(wrap(iu + 1, pt.len)), j, lon[iu])) {
        lon[iu] = j;
        // The C loop has no lower bound either; it always ends before that.
        if (iu == 0) break;
        iu -= 1;
    }
    return lon;
}

inline fn dirBit(dx: i32, dy: i32) u4 {
    return @as(u4, 1) << @intCast(@divTrunc(3 + 3 * dx + dy, 2));
}

inline fn penalty3(pt: []const Point, sums: []const Sums, i: usize, j_in: usize) f64 {
    const n = pt.len;
    var j = j_in;
    const si = sums[i];
    var x: f64 = undefined;
    var y: f64 = undefined;
    var x2: f64 = undefined;
    var xy: f64 = undefined;
    var y2: f64 = undefined;
    var k: f64 = undefined;
    if (j < n) {
        const sj = sums[j + 1];
        x = sj.x - si.x;
        y = sj.y - si.y;
        x2 = sj.x2 - si.x2;
        xy = sj.xy - si.xy;
        y2 = sj.y2 - si.y2;
        k = dbl(j + 1 - i);
    } else {
        j -= n;
        const sj = sums[j + 1];
        const sn = sums[n];
        x = sj.x - si.x + sn.x;
        y = sj.y - si.y + sn.y;
        x2 = sj.x2 - si.x2 + sn.x2;
        xy = sj.xy - si.xy + sn.xy;
        y2 = sj.y2 - si.y2 + sn.y2;
        k = dbl(j + 1 + n - i);
    }

    const pi = pt[i];
    const pj = pt[j];
    const px = dbl(pi.x + pj.x) / 2.0 - dbl(pt[0].x);
    const py = dbl(pi.y + pj.y) / 2.0 - dbl(pt[0].y);
    const ey = dbl(pj.x - pi.x);
    const ex = dbl(-(pj.y - pi.y));

    const a = ((x2 - 2 * x * px) / k + px * px);
    const b = ((xy - x * py - y * px) / k + px * py);
    const c = ((y2 - 2 * y * py) / k + py * py);
    return @sqrt(ex * ex * a + 2 * ex * ey * b + ey * ey * c);
}

/// Stage 2: the optimal polygon, as indices into `pt`.
fn bestPolygon(tmp: Allocator, pt: []const Point, lon: []const i32, sums: []const Sums) ![]u32 {
    const n = pt.len;
    const ni: i32 = @intCast(n);
    const pen = try tmp.alloc(f64, n + 1);
    const prev = try tmp.alloc(u32, n + 1);
    const clip0 = try tmp.alloc(u32, n);
    const clip1 = try tmp.alloc(u32, n + 1);
    const seg0 = try tmp.alloc(u32, n + 1);
    const seg1 = try tmp.alloc(u32, n + 1);
    clip1[0] = 0;

    for (clip0, 0..) |*out, i| {
        var c: usize = @intCast(mod(lon[if (i == 0) n - 1 else i - 1] - 1, ni));
        if (c == i) c = wrap(i + 1, n);
        out.* = @intCast(if (c < i) n else c);
    }

    // j <= clip0[i] iff clip1[j] <= i
    var j: usize = 1;
    for (clip0, 0..) |c, i| {
        while (j <= c) : (j += 1) clip1[j] = @intCast(i);
    }

    // seg0[j]: longest path from 0 with j segments.
    var i: usize = 0;
    j = 0;
    while (i < n) : (j += 1) {
        seg0[j] = @intCast(i);
        i = clip0[i];
    }
    seg0[j] = @intCast(n);
    const m = j;

    // seg1[j]: longest path to n with m-j segments.
    i = n;
    j = m;
    while (j > 0) : (j -= 1) {
        seg1[j] = @intCast(i);
        i = clip1[i];
    }
    seg1[0] = 0;

    // Shortest path with m segments.
    pen[0] = 0;
    j = 1;
    while (j <= m) : (j += 1) {
        i = seg1[j];
        while (i <= seg0[j]) : (i += 1) {
            var best: f64 = -1;
            var k: isize = seg0[j - 1];
            while (k >= clip1[i]) : (k -= 1) {
                const ku: usize = @intCast(k);
                const thispen = penalty3(pt, sums, ku, i) + pen[ku];
                if (best < 0 or thispen < best) {
                    prev[i] = @intCast(ku);
                    best = thispen;
                }
            }
            pen[i] = best;
        }
    }

    const po = try tmp.alloc(u32, m);
    i = n;
    j = m;
    while (i > 0) {
        j -= 1;
        i = prev[i];
        po[j] = @intCast(i);
    }
    return po;
}

/// Center and slope of the line i..j, 0 <= i < n, i < j < 2n.
fn pointSlope(sums: []const Sums, i: usize, j_in: usize, ctr: *DPoint, dir: *DPoint) void {
    const n = sums.len - 1;
    var j = j_in;
    var r: f64 = 0;
    while (j >= n) {
        j -= n;
        r += 1;
    }
    const sj = sums[j + 1];
    const si = sums[i];
    const sn = sums[n];
    const x = sj.x - si.x + r * sn.x;
    const y = sj.y - si.y + r * sn.y;
    const x2 = sj.x2 - si.x2 + r * sn.x2;
    const xy = sj.xy - si.xy + r * sn.xy;
    const y2 = sj.y2 - si.y2 + r * sn.y2;
    const k = dbl(j + 1) - dbl(i) + r * dbl(n);

    ctr.* = .{ .x = x / k, .y = y / k };

    var a = (x2 - x * x / k) / k;
    const b = (xy - x * y / k) / k;
    var c = (y2 - y * y / k) / k;
    const lambda2 = (a + c + @sqrt((a - c) * (a - c) + 4 * b * b)) / 2;
    a -= lambda2;
    c -= lambda2;

    var l: f64 = undefined;
    if (@abs(a) >= @abs(c)) {
        l = @sqrt(a * a + b * b);
        if (l != 0) dir.* = .{ .x = -b / l, .y = a / l };
    } else {
        l = @sqrt(c * c + b * b);
        if (l != 0) dir.* = .{ .x = -c / l, .y = b / l };
    }
    if (l == 0) dir.* = .{ .x = 0, .y = 0 };
}

const QuadForm = [3][3]f64;

inline fn quadForm(q: *const QuadForm, w: DPoint) f64 {
    const v: [3]f64 = .{ w.x, w.y, 1 };
    var sum: f64 = 0.0;
    inline for (0..3) |i| {
        inline for (0..3) |j| sum += v[i] * q[i][j] * v[j];
    }
    return sum;
}

/// Stage 3: move the polygon vertices to the best spot in their unit square.
fn adjustVertices(arena: Allocator, tmp: Allocator, pt: []const Point, po: []const u32, sums: []const Sums) !Curve {
    const m = po.len;
    const n = pt.len;
    const x0 = dbl(pt[0].x);
    const y0 = dbl(pt[0].y);
    const ctr = try tmp.alloc(DPoint, m);
    const dir = try tmp.alloc(DPoint, m);
    const q = try tmp.alloc(QuadForm, m);
    const curve: Curve = try .init(arena, m);

    for (0..m) |i| {
        const next = po[wrap(i + 1, m)];
        const j = if (next >= po[i]) next else next + n;
        pointSlope(sums, po[i], j, &ctr[i], &dir[i]);
    }

    // Each line segment as a singular quadratic form.
    for (0..m) |i| {
        const d = sq(dir[i].x) + sq(dir[i].y);
        if (d == 0.0) {
            q[i] = @splat(@splat(0));
        } else {
            var v: [3]f64 = undefined;
            v[0] = dir[i].y;
            v[1] = -dir[i].x;
            v[2] = -v[1] * ctr[i].y - v[0] * ctr[i].x;
            for (0..3) |l| {
                for (0..3) |k| q[i][l][k] = v[l] * v[k] / d;
            }
        }
    }

    for (0..m) |i| {
        const s: DPoint = .{ .x = dbl(pt[po[i]].x - pt[0].x), .y = dbl(pt[po[i]].y - pt[0].y) };
        const j = if (i == 0) m - 1 else i - 1;
        var qq: QuadForm = undefined;
        for (0..3) |l| {
            for (0..3) |k| qq[l][k] = q[j][l][k] + q[i][l][k];
        }

        var w: DPoint = undefined;
        while (true) {
            const det = qq[0][0] * qq[1][1] - qq[0][1] * qq[1][0];
            if (det != 0.0) {
                w.x = (-qq[0][2] * qq[1][1] + qq[1][2] * qq[0][1]) / det;
                w.y = (qq[0][2] * qq[1][0] - qq[1][2] * qq[0][0]) / det;
                break;
            }
            // Parallel lines: add an orthogonal axis through the center.
            var v: [3]f64 = undefined;
            if (qq[0][0] > qq[1][1]) {
                v[0] = -qq[0][1];
                v[1] = qq[0][0];
            } else if (qq[1][1] != 0) {
                v[0] = -qq[1][1];
                v[1] = qq[1][0];
            } else {
                v[0] = 1;
                v[1] = 0;
            }
            const d = sq(v[0]) + sq(v[1]);
            v[2] = -v[1] * s.y - v[0] * s.x;
            for (0..3) |l| {
                for (0..3) |k| qq[l][k] += v[l] * v[k] / d;
            }
        }
        if (@abs(w.x - s.x) <= 0.5 and @abs(w.y - s.y) <= 0.5) {
            curve.vertex[i] = .{ .x = w.x + x0, .y = w.y + y0 };
            continue;
        }

        // Minimize on the boundary of the unit square instead.
        var min = quadForm(&qq, s);
        var best = s;
        if (qq[0][0] != 0.0) {
            for (0..2) |z| {
                w.y = s.y - 0.5 + dbl(z);
                w.x = -(qq[0][1] * w.y + qq[0][2]) / qq[0][0];
                const cand = quadForm(&qq, w);
                if (@abs(w.x - s.x) <= 0.5 and cand < min) {
                    min = cand;
                    best = w;
                }
            }
        }
        if (qq[1][1] != 0.0) {
            for (0..2) |z| {
                w.x = s.x - 0.5 + dbl(z);
                w.y = -(qq[1][0] * w.x + qq[1][2]) / qq[1][1];
                const cand = quadForm(&qq, w);
                if (@abs(w.y - s.y) <= 0.5 and cand < min) {
                    min = cand;
                    best = w;
                }
            }
        }
        for (0..2) |l| {
            for (0..2) |k| {
                w.x = s.x - 0.5 + dbl(l);
                w.y = s.y - 0.5 + dbl(k);
                const cand = quadForm(&qq, w);
                if (cand < min) {
                    min = cand;
                    best = w;
                }
            }
        }
        curve.vertex[i] = .{ .x = best.x + x0, .y = best.y + y0 };
    }
    return curve;
}

/// Stage 4: smoothing and corner analysis.
fn smooth(curve: Curve, alphamax: f64) void {
    const m = curve.vertex.len;
    const vertex = curve.vertex;
    for (0..m) |i| {
        const j = (i + 1) % m;
        const k = (i + 2) % m;
        const p4 = interval(0.5, vertex[k], vertex[j]);

        var alpha: f64 = undefined;
        const denom = ddenom(vertex[i], vertex[k]);
        if (denom != 0.0) {
            const dd = @abs(dpara(vertex[i], vertex[j], vertex[k]) / denom);
            alpha = if (dd > 1) (1 - 1.0 / dd) else 0;
            alpha = alpha / 0.75;
        } else {
            alpha = @as(f64, 4.0) / @as(f64, 3.0);
        }

        if (alpha >= alphamax) {
            curve.tag[j] = .corner;
            curve.c[j][1] = vertex[j];
            curve.c[j][2] = p4;
        } else {
            if (alpha < 0.55) {
                alpha = 0.55;
            } else if (alpha > 1) {
                alpha = 1;
            }
            curve.tag[j] = .curveto;
            curve.c[j] = .{
                interval(0.5 + 0.5 * alpha, vertex[i], vertex[j]),
                interval(0.5 + 0.5 * alpha, vertex[k], vertex[j]),
                p4,
            };
        }
        curve.alpha[j] = alpha;
    }
}

const Opti = struct {
    pen: f64,
    c: [2]DPoint,
    s: f64,
    alpha: f64,
};

/// Best single curve from i+.5 to j+.5, or null when there is none.
fn optiPenalty(curve: Curve, i: usize, j: usize, opttolerance: f64, convc: []const i32, areac: []const f64) ?Opti {
    const m = curve.vertex.len;
    const vertex = curve.vertex;
    if (i == j) return null;

    const next_i = wrap(i + 1, m);
    var k = i;
    var k1 = next_i;
    const conv = convc[k1];
    if (conv == 0) return null;
    var d = ddist(vertex[i], vertex[next_i]);
    k = k1;
    while (k != j) : (k = k1) {
        k1 = wrap(k + 1, m);
        const k2 = (k + 2) % m;
        if (convc[k1] != conv) return null;
        if (sign(cprod(vertex[i], vertex[next_i], vertex[k1], vertex[k2])) != conv) return null;
        if (iprod1(vertex[i], vertex[next_i], vertex[k1], vertex[k2]) < d * ddist(vertex[k1], vertex[k2]) * cos179) return null;
    }

    const p0 = curve.c[i][2];
    var p1 = vertex[next_i];
    var p2 = vertex[j];
    const p3 = curve.c[j][2];

    var area = areac[j] - areac[i];
    area -= dpara(vertex[0], curve.c[i][2], curve.c[j][2]) / 2;
    if (i >= j) area += areac[m];

    // A is the area of the triangle (p0,o,p3), o = p0p1 x p2p3.
    const a1 = dpara(p0, p1, p2);
    const a2 = dpara(p0, p1, p3);
    const a3 = dpara(p0, p2, p3);
    const a4 = a1 + a3 - a2;
    if (a2 == a1) return null;

    var t = a3 / (a3 - a4);
    const s = a2 / (a2 - a1);
    const a = a2 * t / 2.0;
    if (a == 0.0) return null;

    const r = area / a;
    const alpha = 2 - @sqrt(4 - r / 0.3);

    var res: Opti = .{
        .c = .{ interval(t * alpha, p0, p1), interval(s * alpha, p3, p2) },
        .alpha = alpha,
        .s = s,
        .pen = 0,
    };
    p1 = res.c[0];
    p2 = res.c[1];

    // Tangency with edges.
    k = next_i;
    while (k != j) : (k = k1) {
        k1 = wrap(k + 1, m);
        t = tangent(p0, p1, p2, p3, vertex[k], vertex[k1]);
        if (t < -0.5) return null;
        const pt = bezier(t, p0, p1, p2, p3);
        d = ddist(vertex[k], vertex[k1]);
        if (d == 0.0) return null;
        const d1 = dpara(vertex[k], vertex[k1], pt) / d;
        if (@abs(d1) > opttolerance) return null;
        if (iprod(vertex[k], vertex[k1], pt) < 0 or iprod(vertex[k1], vertex[k], pt) < 0) return null;
        res.pen += sq(d1);
    }

    // Corners.
    k = i;
    while (k != j) : (k = k1) {
        k1 = wrap(k + 1, m);
        const ck = curve.c[k][2];
        const ck1 = curve.c[k1][2];
        t = tangent(p0, p1, p2, p3, ck, ck1);
        if (t < -0.5) return null;
        const pt = bezier(t, p0, p1, p2, p3);
        d = ddist(ck, ck1);
        if (d == 0.0) return null;
        var d1 = dpara(ck, ck1, pt) / d;
        var d2 = dpara(ck, ck1, vertex[k1]) / d;
        d2 *= 0.75 * curve.alpha[k1];
        if (d2 < 0) {
            d1 = -d1;
            d2 = -d2;
        }
        if (d1 < d2 - opttolerance) return null;
        if (d1 < d2) res.pen += sq(d1 - d2);
    }
    return res;
}

/// Stage 5: join sequences of bezier segments where possible.
fn optiCurve(arena: Allocator, tmp: Allocator, curve: Curve, opttolerance: f64) !Curve {
    const m = curve.vertex.len;
    const vertex = curve.vertex;
    const pt = try tmp.alloc(u32, m + 1);
    const pen = try tmp.alloc(f64, m + 1);
    const len = try tmp.alloc(u32, m + 1);
    const opt = try tmp.alloc(Opti, m + 1);
    const convc = try tmp.alloc(i32, m);
    const areac = try tmp.alloc(f64, m + 1);

    // +1 = right turn, -1 = left turn, 0 = corner
    for (convc, 0..) |*c, i| {
        c.* = if (curve.tag[i] == .curveto)
            sign(dpara(vertex[if (i == 0) m - 1 else i - 1], vertex[i], vertex[wrap(i + 1, m)]))
        else
            0;
    }

    var area: f64 = 0.0;
    areac[0] = 0.0;
    const p0 = vertex[0];
    for (0..m) |i| {
        const next = wrap(i + 1, m);
        if (curve.tag[next] == .curveto) {
            const alpha = curve.alpha[next];
            area += 0.3 * alpha * (4 - alpha) * dpara(curve.c[i][2], vertex[next], curve.c[next][2]) / 2;
            area += dpara(p0, curve.c[i][2], curve.c[next][2]) / 2;
        }
        areac[i + 1] = area;
    }

    pen[0] = 0;
    len[0] = 0;
    for (1..m + 1) |j| {
        pt[j] = @intCast(j - 1);
        pen[j] = pen[j - 1];
        len[j] = len[j - 1] + 1;
        if (j < 2) continue;
        var i = j - 1;
        while (i > 0) {
            i -= 1;
            const o = optiPenalty(curve, i, wrap(j, m), opttolerance, convc, areac) orelse break;
            if (len[j] > len[i] + 1 or (len[j] == len[i] + 1 and pen[j] > pen[i] + o.pen)) {
                pt[j] = @intCast(i);
                pen[j] = pen[i] + o.pen;
                len[j] = len[i] + 1;
                opt[j] = o;
            }
        }
    }

    const om = len[m];
    const out: Curve = try .init(arena, om);
    var j = m;
    var i: usize = om;
    while (i > 0) {
        i -= 1;
        const jm = wrap(j, m);
        if (pt[j] == j - 1) {
            out.tag[i] = curve.tag[jm];
            out.c[i] = curve.c[jm];
            out.vertex[i] = vertex[jm];
            out.alpha[i] = curve.alpha[jm];
        } else {
            out.tag[i] = .curveto;
            out.c[i] = .{ opt[j].c[0], opt[j].c[1], curve.c[jm][2] };
            out.vertex[i] = interval(opt[j].s, curve.c[jm][2], vertex[jm]);
            out.alpha[i] = opt[j].alpha;
        }
        j = pt[j];
    }
    return out;
}

test "square traces to a closed curve" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const bm: Bitmap = try .init(gpa, 100, 20);
    defer bm.deinit(gpa);
    var y: i32 = 4;
    while (y < 14) : (y += 1) {
        var x: i32 = 60;
        while (x < 70) : (x += 1) bm.set(x, y);
    }
    const p = (try trace(arena.allocator(), &scratch, bm, .{})).?;
    try std.testing.expect(p.sibling == null and p.childlist == null);
    try std.testing.expectEqual(4, p.curve.tag.len);
    for (p.curve.tag) |t| try std.testing.expectEqual(.corner, t);
}
