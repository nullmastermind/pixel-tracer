//! PNG decoder: every color type, bit depth and interlacing, to 8-bit RGBA.
const std = @import("std");
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

pub const Image = struct {
    width: u32,
    height: u32,
    /// RGBA, 4 bytes per pixel, not premultiplied.
    pixels: []u8,
    /// From the pHYs chunk.
    density: ?Density,

    pub const Density = struct {
        x: u32,
        y: u32,
        /// Otherwise the unit is unknown.
        per_meter: bool,
    };

    pub fn deinit(im: Image, gpa: Allocator) void {
        gpa.free(im.pixels);
    }
};

pub const Error = error{
    NotPng,
    PngTruncated,
    PngCorrupt,
    PngBadChecksum,
    PngUnsupported,
    PngTooLarge,
    OutOfMemory,
};

const signature = "\x89PNG\r\n\x1a\n";

const ColorType = enum(u8) {
    gray = 0,
    rgb = 2,
    palette = 3,
    gray_alpha = 4,
    rgba = 6,

    fn channels(t: ColorType) u8 {
        return switch (t) {
            .gray, .palette => 1,
            .gray_alpha => 2,
            .rgb => 3,
            .rgba => 4,
        };
    }
};

const Header = struct {
    width: u32,
    height: u32,
    depth: u8,
    color: ColorType,
    interlaced: bool,

    fn parse(d: []const u8) Error!Header {
        if (d.len != 13) return error.PngCorrupt;
        const h: Header = .{
            .width = std.mem.readInt(u32, d[0..4], .big),
            .height = std.mem.readInt(u32, d[4..8], .big),
            .depth = d[8],
            .color = switch (d[9]) {
                0 => .gray,
                2 => .rgb,
                3 => .palette,
                4 => .gray_alpha,
                6 => .rgba,
                else => return error.PngCorrupt,
            },
            .interlaced = switch (d[12]) {
                0 => false,
                1 => true,
                else => return error.PngCorrupt,
            },
        };
        if (h.width == 0 or h.height == 0 or d[10] != 0 or d[11] != 0) return error.PngCorrupt;
        const ok = switch (h.color) {
            .gray => h.depth == 1 or h.depth == 2 or h.depth == 4 or h.depth == 8 or h.depth == 16,
            .palette => h.depth == 1 or h.depth == 2 or h.depth == 4 or h.depth == 8,
            else => h.depth == 8 or h.depth == 16,
        };
        if (!ok) return error.PngCorrupt;
        // Coordinates and areas have to fit the tracer's 32-bit integers.
        if (h.width > 65535 or h.height > 65535 or @as(u64, h.width) * h.height > 1 << 29) return error.PngTooLarge;
        return h;
    }

    fn rowBytes(h: Header, width: u32) usize {
        return (@as(usize, width) * h.color.channels() * h.depth + 7) / 8;
    }
};

const Pass = struct { x0: u32, y0: u32, dx: u32, dy: u32 };

const adam7 = [7]Pass{
    .{ .x0 = 0, .y0 = 0, .dx = 8, .dy = 8 },
    .{ .x0 = 4, .y0 = 0, .dx = 8, .dy = 8 },
    .{ .x0 = 0, .y0 = 4, .dx = 4, .dy = 8 },
    .{ .x0 = 2, .y0 = 0, .dx = 4, .dy = 4 },
    .{ .x0 = 0, .y0 = 2, .dx = 2, .dy = 4 },
    .{ .x0 = 1, .y0 = 0, .dx = 2, .dy = 2 },
    .{ .x0 = 0, .y0 = 1, .dx = 1, .dy = 2 },
};
const progressive = [1]Pass{.{ .x0 = 0, .y0 = 0, .dx = 1, .dy = 1 }};

const Colors = struct {
    palette: [256][4]u8 = @splat(.{ 0, 0, 0, 255 }),
    palette_len: usize = 0,
    /// The transparent sample values of gray and RGB images.
    key: ?[3]u16 = null,
};

pub fn decode(gpa: Allocator, file: []const u8) Error!Image {
    if (file.len < signature.len or !std.mem.eql(u8, file[0..signature.len], signature)) return error.NotPng;

    var header: ?Header = null;
    var colors: Colors = .{};
    var density: ?Image.Density = null;
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);

    var pos: usize = signature.len;
    while (true) {
        if (file.len - pos < 12) return error.PngTruncated;
        const len = std.mem.readInt(u32, file[pos..][0..4], .big);
        if (len > file.len - pos - 12) return error.PngTruncated;
        const kind = file[pos + 4 ..][0..4];
        const body = file[pos + 8 ..][0..len];
        const crc = std.mem.readInt(u32, file[pos + 8 + len ..][0..4], .big);
        const crc_ok = std.hash.Crc32.hash(file[pos + 4 ..][0 .. len + 4]) == crc;
        pos += 12 + @as(usize, len);

        const critical = kind[0] & 0x20 == 0;
        if (!crc_ok) {
            if (critical) return error.PngBadChecksum;
            continue;
        }
        if (std.mem.eql(u8, kind, "IHDR")) {
            if (header != null) return error.PngCorrupt;
            header = try .parse(body);
            continue;
        }
        const h = header orelse return error.PngCorrupt;
        if (std.mem.eql(u8, kind, "IDAT")) {
            try data.appendSlice(gpa, body);
        } else if (std.mem.eql(u8, kind, "IEND")) {
            break;
        } else if (std.mem.eql(u8, kind, "PLTE")) {
            if (h.color != .palette) continue;
            if (len % 3 != 0 or len == 0 or len > 768) return error.PngCorrupt;
            colors.palette_len = len / 3;
            for (colors.palette[0..colors.palette_len], 0..) |*c, i| c[0..3].* = body[i * 3 ..][0..3].*;
        } else if (std.mem.eql(u8, kind, "tRNS")) {
            switch (h.color) {
                .palette => for (body[0..@min(len, 256)], 0..) |a, i| {
                    colors.palette[i][3] = a;
                },
                .gray => if (len == 2) {
                    const v = std.mem.readInt(u16, body[0..2], .big);
                    colors.key = .{ v, v, v };
                },
                .rgb => if (len == 6) {
                    colors.key = .{
                        std.mem.readInt(u16, body[0..2], .big),
                        std.mem.readInt(u16, body[2..4], .big),
                        std.mem.readInt(u16, body[4..6], .big),
                    };
                },
                else => {},
            }
        } else if (std.mem.eql(u8, kind, "pHYs")) {
            if (len == 9) density = .{
                .x = std.mem.readInt(u32, body[0..4], .big),
                .y = std.mem.readInt(u32, body[4..8], .big),
                .per_meter = body[8] == 1,
            };
        } else if (critical) {
            return error.PngUnsupported;
        }
    }
    const h = header orelse return error.PngCorrupt;
    if (data.items.len == 0) return error.PngTruncated;
    if (h.color == .palette and colors.palette_len == 0) return error.PngCorrupt;

    const raw = try inflate(gpa, h, data.items);
    defer gpa.free(raw);

    const pixels = try gpa.alloc(u8, @as(usize, h.width) * h.height * 4);
    errdefer gpa.free(pixels);
    const passes: []const Pass = if (h.interlaced) &adam7 else &progressive;
    var offset: usize = 0;
    for (passes) |pass| {
        const w = passSize(h.width, pass.x0, pass.dx);
        const rows = passSize(h.height, pass.y0, pass.dy);
        if (w == 0 or rows == 0) continue;
        const stride = h.rowBytes(w);
        const bpp = @max(1, h.color.channels() * h.depth / 8);
        var prev: ?[]const u8 = null;
        for (0..rows) |r| {
            const filter = raw[offset];
            const row = raw[offset + 1 ..][0..stride];
            offset += 1 + stride;
            try unfilter(filter, row, prev, bpp);
            prev = row;
            const y = pass.y0 + r * pass.dy;
            const out = pixels[(y * h.width + pass.x0) * 4 ..];
            expandRow(h, &colors, row, w, out, pass.dx);
        }
    }
    return .{ .width = h.width, .height = h.height, .pixels = pixels, .density = density };
}

fn passSize(size: u32, start: u32, step: u32) u32 {
    return if (size <= start) 0 else (size - start + step - 1) / step;
}

fn inflate(gpa: Allocator, h: Header, data: []const u8) Error![]u8 {
    var total: usize = 0;
    const passes: []const Pass = if (h.interlaced) &adam7 else &progressive;
    for (passes) |pass| {
        const w = passSize(h.width, pass.x0, pass.dx);
        if (w > 0) total += (1 + h.rowBytes(w)) * @as(usize, passSize(h.height, pass.y0, pass.dy));
    }
    const raw = try gpa.alloc(u8, total);
    errdefer gpa.free(raw);
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var input: std.Io.Reader = .fixed(data);
    var inflater: flate.Decompress = .init(&input, .zlib, window);
    inflater.reader.readSliceAll(raw) catch |err| switch (err) {
        error.EndOfStream => return error.PngTruncated,
        error.ReadFailed => return switch (inflater.err orelse error.ReadFailed) {
            error.EndOfStream => error.PngTruncated,
            else => error.PngCorrupt,
        },
    };
    return raw;
}

fn unfilter(filter: u8, row: []u8, prev: ?[]const u8, bpp: usize) Error!void {
    switch (filter) {
        0 => {},
        1 => for (row[bpp..], row[0 .. row.len - bpp]) |*x, a| {
            x.* +%= a;
        },
        2 => if (prev) |up| for (row, up) |*x, b| {
            x.* +%= b;
        },
        3 => for (row, 0..) |*x, i| {
            const a: u16 = if (i >= bpp) row[i - bpp] else 0;
            const b: u16 = if (prev) |up| up[i] else 0;
            x.* +%= @intCast((a + b) / 2);
        },
        4 => for (row, 0..) |*x, i| {
            const a: i16 = if (i >= bpp) row[i - bpp] else 0;
            const b: i16 = if (prev) |up| up[i] else 0;
            const c: i16 = if (i >= bpp) (if (prev) |up| up[i - bpp] else 0) else 0;
            const p = a + b - c;
            const pa = @abs(p - a);
            const pb = @abs(p - b);
            const pc = @abs(p - c);
            const pred = if (pa <= pb and pa <= pc) a else if (pb <= pc) b else c;
            x.* +%= @intCast(pred);
        },
        else => return error.PngCorrupt,
    }
}

/// Convert one row; `out` gets a pixel every `step` pixels.
fn expandRow(h: Header, colors: *const Colors, row: []const u8, width: u32, out: []u8, step: u32) void {
    const wide = h.depth == 16;
    const bytes: usize = if (wide) 2 else 1;
    const channels = h.color.channels();
    for (0..width) |x| {
        const px = out[x * step * 4 ..][0..4];
        switch (h.color) {
            .palette => px.* = colors.palette[smallSample(row, x, h.depth)],
            .gray => {
                const v: u16 = if (wide) std.mem.readInt(u16, row[x * 2 ..][0..2], .big) else smallSample(row, x, h.depth);
                const g: u8 = switch (h.depth) {
                    1 => @intCast(v * 0xff),
                    2 => @intCast(v * 0x55),
                    4 => @intCast(v * 0x11),
                    8 => @intCast(v),
                    else => @intCast(v >> 8),
                };
                const transparent = if (colors.key) |k| k[0] == v else false;
                px.* = .{ g, g, g, if (transparent) 0 else 255 };
            },
            .gray_alpha => {
                const s = row[x * channels * bytes ..];
                px.* = .{ s[0], s[0], s[0], s[bytes] };
            },
            .rgb => {
                const s = row[x * channels * bytes ..];
                px.* = .{ s[0], s[bytes], s[2 * bytes], 255 };
                if (colors.key) |k| {
                    const v: [3]u16 = if (wide) .{
                        std.mem.readInt(u16, s[0..2], .big),
                        std.mem.readInt(u16, s[2..4], .big),
                        std.mem.readInt(u16, s[4..6], .big),
                    } else .{ s[0], s[1], s[2] };
                    if (std.mem.eql(u16, &v, &k)) px[3] = 0;
                }
            },
            .rgba => {
                const s = row[x * channels * bytes ..];
                px.* = .{ s[0], s[bytes], s[2 * bytes], s[3 * bytes] };
            },
        }
    }
}

fn smallSample(row: []const u8, x: usize, depth: u8) u8 {
    if (depth == 8) return row[x];
    const bit = x * depth;
    const shift: u3 = @intCast(8 - depth - bit % 8);
    const mask = (@as(u8, 1) << @intCast(depth)) - 1;
    return row[bit / 8] >> shift & mask;
}
