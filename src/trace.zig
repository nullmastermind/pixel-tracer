//! The multi-scan color trace of Inkscape (PotraceTracingEngine::traceQuant):
//! reduce the colors, then trace one bitmap per color.
const std = @import("std");
const Allocator = std.mem.Allocator;
const potrace = @import("potrace.zig");
const quantize = @import("quantize.zig");
const svg_path = @import("svg_path.zig");
const Rgb = quantize.Rgb;

pub const Options = struct {
    /// Number of colors, 1 to 256.
    scans: u16 = 256,
    /// Blur a little before reducing the colors.
    smooth: bool = false,
    /// Stack the layers without gaps instead of tiling them.
    stack: bool = true,
    /// Drop the last (brightest) layer.
    remove_background: bool = true,
    potrace: potrace.Params = .{},
    /// Number of threads, 0 for one per CPU.
    threads: usize = 0,
};

pub const Layer = struct {
    color: Rgb,
    /// SVG path data.
    d: []const u8,
    nodes: usize,
};

pub const Result = struct {
    /// From dark to bright; when stacked, each one covers all before it.
    layers: []Layer,
    /// `layers` followed by the empty and dropped ones.
    all: []Layer,

    pub fn deinit(r: Result, gpa: Allocator) void {
        for (r.all) |l| gpa.free(l.d);
        gpa.free(r.all);
    }
};

/// Trace an RGBA image. `gpa` must be thread-safe.
pub fn trace(gpa: Allocator, rgba: []const u8, width: usize, height: usize, transform: svg_path.Transform, options: Options) !Result {
    const reduced = blk: {
        const pixels = try onWhite(gpa, rgba);
        defer gpa.free(pixels);
        if (!options.smooth) break :blk try quantize.quantize(gpa, pixels, options.scans);
        const blurred = try quantize.gaussian(gpa, pixels, width, height);
        defer gpa.free(blurred);
        break :blk try quantize.quantize(gpa, blurred, options.scans);
    };
    defer reduced.deinit(gpa);

    const layers = try gpa.alloc(Layer, reduced.palette.len);
    for (layers, reduced.palette) |*l, c| l.* = .{ .color = c, .d = "", .nodes = 0 };
    var job: Job = .{
        .gpa = gpa,
        .image = reduced,
        .width = width,
        .height = height,
        .transform = transform,
        .options = options,
        .layers = layers,
    };
    errdefer {
        for (layers) |l| gpa.free(l.d);
        gpa.free(layers);
    }
    try job.run();

    var n: usize = 0;
    for (layers) |*l| {
        if (l.d.len == 0) continue;
        std.mem.swap(Layer, &layers[n], l);
        n += 1;
    }
    if (n > 1 and options.remove_background) n -= 1;
    return .{ .layers = layers[0..n], .all = layers };
}

/// Blend with white, with the rounding of gdkPixbufToRgbMap().
fn onWhite(gpa: Allocator, rgba: []const u8) ![]Rgb {
    const out = try gpa.alloc(Rgb, rgba.len / 4);
    for (out, 0..) |*o, i| {
        const p = rgba[i * 4 ..][0..4];
        const a: u32 = p[3];
        const white = 255 - a;
        o.* = .{
            .r = @intCast(p[0] * a / 256 + white),
            .g = @intCast(p[1] * a / 256 + white),
            .b = @intCast(p[2] * a / 256 + white),
        };
    }
    return out;
}

const Job = struct {
    gpa: Allocator,
    image: quantize.Indexed,
    width: usize,
    height: usize,
    transform: svg_path.Transform,
    options: Options,
    layers: []Layer,
    next: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),

    fn run(job: *Job) !void {
        const wanted = if (job.options.threads > 0) job.options.threads else std.Thread.getCpuCount() catch 1;
        const count = @max(1, @min(wanted, job.layers.len));
        const threads = try job.gpa.alloc(std.Thread, count - 1);
        defer job.gpa.free(threads);
        var started: usize = 0;
        for (threads) |*t| {
            // Fewer threads are fine, this one does the rest.
            t.* = std.Thread.spawn(.{}, work, .{job}) catch break;
            started += 1;
        }
        job.work();
        for (threads[0..started]) |t| t.join();
        if (job.failed.load(.acquire)) return error.OutOfMemory;
    }

    fn work(job: *Job) void {
        job.workFallible() catch job.failed.store(true, .release);
    }

    fn workFallible(job: *Job) !void {
        var worker: Worker = try .init(job);
        defer worker.deinit();
        while (!job.failed.load(.monotonic)) {
            const i = job.next.fetchAdd(1, .monotonic);
            if (i >= job.layers.len) break;
            try worker.layer(i);
        }
    }
};

/// Buffers that one thread reuses for all its layers.
const Worker = struct {
    job: *Job,
    bitmap: potrace.Bitmap,
    arena: std.heap.ArenaAllocator,
    scratch: std.heap.ArenaAllocator,
    first: svg_path.PathString,
    second: svg_path.PathString,
    third: svg_path.PathString,
    segments: std.ArrayList(svg_path.Segment) = .empty,
    /// Start points that were already used in this layer.
    seen: std.AutoHashMapUnmanaged([2]u64, void) = .empty,

    fn init(job: *Job) !Worker {
        return .{
            .job = job,
            .bitmap = try .init(job.gpa, job.width, job.height),
            .arena = .init(job.gpa),
            .scratch = .init(job.gpa),
            .first = .init(job.gpa),
            .second = .init(job.gpa),
            .third = .init(job.gpa),
        };
    }

    fn deinit(w: *Worker) void {
        w.bitmap.deinit(w.job.gpa);
        w.arena.deinit();
        w.scratch.deinit();
        w.first.deinit();
        w.second.deinit();
        w.third.deinit();
        w.segments.deinit(w.job.gpa);
        w.seen.deinit(w.job.gpa);
    }

    fn layer(w: *Worker, index: usize) !void {
        const job = w.job;
        w.fillBitmap(@intCast(index));
        _ = w.arena.reset(.retain_capacity);
        w.first.reset();
        w.second.reset();
        w.seen.clearRetainingCapacity();

        const paths = try potrace.trace(w.arena.allocator(), &w.scratch, w.bitmap, job.options.potrace);
        const out = &job.layers[index];
        out.nodes = try w.writePaths(paths);
        const raw = try w.first.finish();
        try svg_path.rewrite(job.gpa, &w.second, &w.segments, raw, job.transform);
        var text = try w.second.finish();
        if (!job.transform.isIdentity()) {
            // Inkscape first puts the path in the document as it is, then
            // scales it, so it goes through the text format once more.
            w.third.reset();
            try svg_path.rewrite(job.gpa, &w.third, &w.segments, text, .{});
            text = try w.third.finish();
        }
        out.d = try job.gpa.dupe(u8, text);
    }

    /// Set the pixels of this color, and of all darker ones when stacking.
    fn fillBitmap(w: *Worker, color: u8) void {
        const width = w.job.width;
        const bm = w.bitmap;
        const V = @Vector(64, u8);
        for (0..w.job.height) |y| {
            const row = w.job.image.pixels[y * width ..][0..width];
            const words = bm.map[y * bm.dy ..][0..bm.dy];
            for (words, 0..) |*word, i| {
                const x = i * 64;
                const n = @min(64, width - x);
                var chunk: [64]u8 = undefined;
                const v: V = if (n == 64) row[x..][0..64].* else blk: {
                    @memcpy(chunk[0..n], row[x..][0..n]);
                    @memset(chunk[n..], 0);
                    break :blk chunk;
                };
                const c: V = @splat(color);
                const bits: u64 = if (w.job.options.stack) @bitCast(v <= c) else @bitCast(v == c);
                word.* = if (n == 64) bits else bits & ((@as(u64, 1) << @intCast(n)) - 1);
            }
        }
    }

    /// Returns the number of nodes. A path that ends where another one did is
    /// left out, along with everything inside of it.
    fn writePaths(w: *Worker, first: ?*const potrace.Path) !usize {
        var nodes: usize = 0;
        var it = first;
        while (it) |p| : (it = p.sibling) {
            const curve = p.curve;
            const n = curve.tag.len;
            if (n == 0) continue;
            const start = curve.c[n - 1][2];
            // Adding zero turns -0 into 0.
            const key: [2]u64 = .{ @bitCast(start.x + 0.0), @bitCast(start.y + 0.0) };
            if ((try w.seen.getOrPut(w.job.gpa, key)).found_existing) continue;

            const out = &w.first;
            try out.moveTo(start);
            for (curve.tag, curve.c) |tag, c| switch (tag) {
                .corner => {
                    try out.lineTo(c[1]);
                    try out.lineTo(c[2]);
                },
                .curveto => try out.curveTo(c[0], c[1], c[2]),
            };
            try out.closePath();
            nodes += 1 + n + try w.writePaths(p.childlist);
        }
        return nodes;
    }
};

test {
    _ = potrace;
    _ = svg_path;
}
