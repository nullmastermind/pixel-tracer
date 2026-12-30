//! Color reduction as done by Inkscape's multi-scan tracing: an octree
//! quantizer (src/trace/quantize.cpp) with an optional gaussian pre-filter
//! (src/trace/filterset.cpp).
//!
//! Inkscape merges one tree per pixel. The merged tree only depends on how
//! often each color occurs, so it is built here directly from a histogram,
//! which gives the same palette for a fraction of the work.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Rgb = extern struct {
    r: u8,
    g: u8,
    b: u8,

    fn key(c: Rgb) u32 {
        return @as(u32, c.r) << 16 | @as(u32, c.g) << 8 | c.b;
    }

    fn fromKey(k: u32) Rgb {
        return .{ .r = @truncate(k >> 16), .g = @truncate(k >> 8), .b = @truncate(k) };
    }

    fn brightness(c: Rgb) u32 {
        return @as(u32, c.r) + c.g + c.b;
    }
};

pub const max_colors = 256;

pub const Indexed = struct {
    /// Sorted from dark to bright.
    palette: []Rgb,
    /// One palette index per pixel.
    pixels: []u8,

    pub fn deinit(im: Indexed, gpa: Allocator) void {
        gpa.free(im.palette);
        gpa.free(im.pixels);
    }
};

const gauss = [5][5]u32{
    .{ 2, 4, 5, 4, 2 },
    .{ 4, 9, 12, 9, 4 },
    .{ 5, 12, 15, 12, 5 },
    .{ 4, 9, 12, 9, 4 },
    .{ 2, 4, 5, 4, 2 },
};

/// 5x5 gaussian blur; the outermost two pixels are copied.
pub fn gaussian(gpa: Allocator, src: []const Rgb, width: usize, height: usize) ![]Rgb {
    const dst = try gpa.dupe(Rgb, src);
    if (width < 5 or height < 5) return dst;
    for (2..height - 2) |y| {
        for (2..width - 2) |x| {
            var r: u32 = 0;
            var g: u32 = 0;
            var b: u32 = 0;
            inline for (gauss, 0..) |line, i| {
                const row = src[(y + i - 2) * width + x - 2 ..][0..5];
                inline for (line, 0..) |weight, j| {
                    r += weight * row[j].r;
                    g += weight * row[j].g;
                    b += weight * row[j].b;
                }
            }
            dst[y * width + x] = .{ .r = @intCast(r / 159), .g = @intCast(g / 159), .b = @intCast(b / 159) };
        }
    }
    return dst;
}

/// Distinct colors, their pixel counts, and a map from pixel to color.
const Histogram = struct {
    colors: std.ArrayList(Rgb) = .empty,
    counts: std.ArrayList(u32) = .empty,
    ids: []u32,

    fn init(gpa: Allocator, pixels: []const Rgb) !Histogram {
        var h: Histogram = .{ .ids = try gpa.alloc(u32, pixels.len) };
        errdefer h.deinit(gpa);
        // Open addressing table of color id + 1.
        var table = try gpa.alloc(u32, 1024);
        defer gpa.free(table);
        @memset(table, 0);

        var last: Rgb = undefined;
        var last_id: u32 = undefined;
        for (pixels, h.ids, 0..) |p, *id, n| {
            if (n == 0 or p.key() != last.key()) {
                last = p;
                var slot = hash(p) & (table.len - 1);
                while (true) : (slot = (slot + 1) & (table.len - 1)) {
                    if (table[slot] == 0) {
                        last_id = @intCast(h.colors.items.len);
                        table[slot] = last_id + 1;
                        try h.colors.append(gpa, p);
                        try h.counts.append(gpa, 0);
                        if (h.colors.items.len * 2 > table.len) {
                            const bigger = try gpa.alloc(u32, table.len * 4);
                            gpa.free(table);
                            table = bigger;
                            @memset(table, 0);
                            for (h.colors.items, 1..) |c, i| {
                                var s = hash(c) & (table.len - 1);
                                while (table[s] != 0) s = (s + 1) & (table.len - 1);
                                table[s] = @intCast(i);
                            }
                        }
                        break;
                    }
                    if (h.colors.items[table[slot] - 1].key() == p.key()) {
                        last_id = table[slot] - 1;
                        break;
                    }
                }
            }
            id.* = last_id;
            h.counts.items[last_id] += 1;
        }
        return h;
    }

    fn deinit(h: *Histogram, gpa: Allocator) void {
        h.colors.deinit(gpa);
        h.counts.deinit(gpa);
        gpa.free(h.ids);
    }

    fn hash(c: Rgb) usize {
        return (c.key() *% 0x9E3779B1) >> 8;
    }
};

const Node = struct {
    parent: ?*Node = null,
    child: [8]?*Node = @splat(null),
    nchild: u32 = 0,
    nleaf: i32 = 1,
    /// Number of low color bits this node spans.
    width: u6 = 0,
    weight: u64,
    rs: u64,
    gs: u64,
    bs: u64,
    /// Minimum impact of removing a leaf at or below this node.
    mi: u64 = 0,

    fn updateLeafImpact(node: *Node) void {
        node.mi = if (node.parent) |p| node.weight << (2 * p.width) else 0;
    }
};

const Leaf = struct {
    /// Color with the bits interleaved as r7 g7 b7 r6 g6 b6 ...
    morton: u32,
    count: u32,

    fn lessThan(_: void, a: Leaf, b: Leaf) bool {
        return a.morton < b.morton;
    }
};

fn spread(v: u8) u32 {
    var out: u32 = 0;
    for (0..8) |i| out |= @as(u32, v >> @intCast(i) & 1) << @intCast(3 * i);
    return out;
}

const spread_table: [256]u32 = blk: {
    @setEvalBranchQuota(10000);
    var t: [256]u32 = undefined;
    for (&t, 0..) |*e, i| e.* = spread(i);
    break :blk t;
};

/// Build the path-compressed octree for leaves sorted by morton code.
fn buildTree(arena: Allocator, leaves: []const Leaf) !*Node {
    const node = try arena.create(Node);
    if (leaves.len == 1) {
        const m = leaves[0].morton;
        const n: u64 = leaves[0].count;
        var rgb: [3]u64 = @splat(0);
        for (0..24) |bit| rgb[bit % 3] |= @as(u64, m >> @intCast(bit) & 1) << @intCast(bit / 3);
        node.* = .{ .weight = n, .rs = rgb[2] * n, .gs = rgb[1] * n, .bs = rgb[0] * n };
        return node;
    }
    // The children differ in the highest octal digit that is not shared.
    const diff = leaves[0].morton ^ leaves[leaves.len - 1].morton;
    const digit: u5 = @intCast((31 - @clz(diff)) / 3);
    node.* = .{ .width = @as(u6, digit) + 1, .nleaf = 0, .weight = 0, .rs = 0, .gs = 0, .bs = 0 };
    var start: usize = 0;
    while (start < leaves.len) {
        const index = leaves[start].morton >> (3 * digit) & 7;
        var end = start + 1;
        while (end < leaves.len and leaves[end].morton >> (3 * digit) & 7 == index) end += 1;
        const child = try buildTree(arena, leaves[start..end]);
        child.parent = node;
        node.child[index] = child;
        node.nchild += 1;
        node.nleaf += child.nleaf;
        node.weight += child.weight;
        node.rs += child.rs;
        node.gs += child.gs;
        node.bs += child.bs;
        start = end;
    }
    return node;
}

/// Remove the leaves whose impact is at most `level`, then refresh the
/// minimum impacts. `count` goes down by one for each color that disappears.
fn strip(ref: *?*Node, count: *i32, level: u64) void {
    const node = ref.* orelse return;
    if (node.nchild == 0) {
        if (node.mi == 0) node.updateLeafImpact();
        if (node.mi > level) return;
        ref.* = null;
        count.* -= 1;
        return;
    }
    if (node.mi != 0 and node.mi > level) return;
    node.nchild = 0;
    node.nleaf = 0;
    node.mi = 0;
    var lonely: *?*Node = undefined;
    for (&node.child) |*slot| {
        if (slot.* == null) continue;
        strip(slot, count, level);
        if (slot.*) |c| {
            lonely = slot;
            node.nchild += 1;
            node.nleaf += c.nleaf;
            if (node.mi == 0 or node.mi > c.mi) node.mi = c.mi;
        }
    }
    if (node.nchild == 0) {
        count.* += 1;
        node.nleaf = 1;
        node.updateLeafImpact();
    } else if (node.nchild == 1) {
        const child = lonely.*.?;
        if (child.nchild == 0) {
            // A single leaf is represented by its parent.
            node.nchild = 0;
            node.nleaf = 1;
            node.updateLeafImpact();
            lonely.* = null;
        } else {
            // Bridge over a node with one child.
            child.parent = node.parent;
            ref.* = child;
        }
    }
}

fn collectPalette(node: *const Node, palette: []Rgb, n: *usize) void {
    if (node.nchild == 0) {
        palette[n.*] = .{
            .r = @intCast(node.rs / node.weight),
            .g = @intCast(node.gs / node.weight),
            .b = @intCast(node.bs / node.weight),
        };
        n.* += 1;
        return;
    }
    for (node.child) |c| if (c) |child| collectPalette(child, palette, n);
}

fn nearest(palette: []const Rgb, c: Rgb) u8 {
    var best: u32 = std.math.maxInt(u32);
    var index: u8 = 0;
    for (palette, 0..) |p, i| {
        const dr = @as(i32, p.r) - c.r;
        const dg = @as(i32, p.g) - c.g;
        const db = @as(i32, p.b) - c.b;
        const d: u32 = @intCast(dr * dr + dg * dg + db * db);
        if (d < best) {
            best = d;
            index = @intCast(i);
        }
    }
    return index;
}

/// Reduce to at most `ncolor` (1..256) colors.
pub fn quantize(gpa: Allocator, pixels: []const Rgb, ncolor: usize) !Indexed {
    std.debug.assert(ncolor > 0 and ncolor <= max_colors and pixels.len > 0);
    var hist: Histogram = try .init(gpa, pixels);
    defer hist.deinit(gpa);
    const colors = hist.colors.items;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const leaves = try arena.alloc(Leaf, colors.len);
    for (leaves, colors, hist.counts.items) |*l, c, n| {
        l.* = .{ .morton = spread_table[c.r] << 2 | spread_table[c.g] << 1 | spread_table[c.b], .count = n };
    }
    std.mem.sortUnstable(Leaf, leaves, {}, Leaf.lessThan);

    var root: ?*Node = try buildTree(arena, leaves);
    var excess = root.?.nleaf - @as(i32, @intCast(ncolor));
    while (excess > 0) strip(&root, &excess, root.?.mi);

    var buf: [max_colors]Rgb = undefined;
    var n: usize = 0;
    collectPalette(root.?, &buf, &n);
    // Stable, like glibc's qsort.
    std.sort.insertion(Rgb, buf[0..n], {}, struct {
        fn lessThan(_: void, a: Rgb, b: Rgb) bool {
            return a.brightness() < b.brightness();
        }
    }.lessThan);

    const map = try arena.alloc(u8, colors.len);
    for (map, colors) |*m, c| m.* = nearest(buf[0..n], c);

    const palette = try gpa.dupe(Rgb, buf[0..n]);
    errdefer gpa.free(palette);
    const out = try gpa.alloc(u8, pixels.len);
    for (out, hist.ids) |*o, id| o.* = map[id];
    return .{ .palette = palette, .pixels = out };
}

test "few colors are kept exactly" {
    const gpa = std.testing.allocator;
    const px = [_]Rgb{
        .{ .r = 255, .g = 255, .b = 255 }, .{ .r = 1, .g = 2, .b = 3 },
        .{ .r = 1, .g = 2, .b = 3 },       .{ .r = 200, .g = 0, .b = 0 },
    };
    const im = try quantize(gpa, &px, 8);
    defer im.deinit(gpa);
    try std.testing.expectEqualSlices(Rgb, &.{ px[1], px[3], px[0] }, im.palette);
    try std.testing.expectEqualSlices(u8, &.{ 2, 0, 0, 1 }, im.pixels);
}

test "many colors are reduced" {
    const gpa = std.testing.allocator;
    var px: [4096]Rgb = undefined;
    for (&px, 0..) |*p, i| p.* = .fromKey(@intCast(i *% 7919 & 0xffffff));
    for ([_]usize{ 1, 2, 7, 256 }) |n| {
        const im = try quantize(gpa, &px, n);
        defer im.deinit(gpa);
        try std.testing.expect(im.palette.len <= n and im.palette.len > 0);
        for (im.pixels) |i| try std.testing.expect(i < im.palette.len);
    }
}
