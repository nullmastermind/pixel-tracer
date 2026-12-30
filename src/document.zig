//! The SVG file around the traced paths.
const std = @import("std");
const Writer = std.Io.Writer;
const png = @import("png.zig");
const svg_path = @import("svg_path.zig");
const trace = @import("trace.zig");

/// Size of the image on the page. Like Inkscape's import, this honours the
/// resolution in the file, rounded to 0.1 dpi; the default is 96 dpi.
pub const Page = struct {
    pixel_width: f64,
    pixel_height: f64,
    width: f64,
    height: f64,

    pub fn init(image: png.Image) Page {
        const w: f64 = @floatFromInt(image.width);
        const h: f64 = @floatFromInt(image.height);
        var xscale: f64 = 1;
        var yscale: f64 = 1;
        if (image.density) |d| {
            if (d.x != 0 and d.y != 0) {
                var x = perInch(d.x);
                var y = perInch(d.y);
                if (!d.per_meter or x == 0 or y == 0) {
                    // Inkscape falls back to ImageMagick's numbers, in whatever
                    // unit they are.
                    const unit: f64 = if (d.per_meter) 100 else 1;
                    x = @as(f64, @floatFromInt(d.x)) / unit;
                    y = @as(f64, @floatFromInt(d.y)) / unit;
                }
                xscale = pixelScale(x);
                yscale = pixelScale(y);
            }
        }
        // The tracer reads the size back from the image element's attributes.
        return .{
            .pixel_width = w,
            .pixel_height = h,
            .width = asWritten(w * xscale),
            .height = asWritten(h * yscale),
        };
    }

    fn pixelScale(dpi: f64) f64 {
        return if (dpi <= 0.05) 960 else 960 / @round(10 * dpi);
    }

    /// png_get_x_pixels_per_inch(): whole dots, from pixels per meter.
    fn perInch(ppm: u32) f64 {
        if (ppm > std.math.maxInt(i32)) return 0;
        return @floatFromInt((@as(u64, ppm) * 127 + 2500) / 5000);
    }

    /// The import writes the attribute, the image element keeps the value in
    /// single precision and writes the attribute again.
    fn asWritten(v: f64) f64 {
        const imported: f32 = @floatCast(reparse(v));
        return reparse(imported);
    }

    fn reparse(v: f64) f64 {
        var buf: [32]u8 = undefined;
        return std.fmt.parseFloat(f64, printG(&buf, v, 8)) catch unreachable;
    }

    pub fn transform(p: Page) svg_path.Transform {
        return .{ .sx = p.width / p.pixel_width, .sy = p.height / p.pixel_height };
    }

    /// The stroke width Inkscape notes down when it scales a path (which has
    /// no stroke, so this has no effect on the picture).
    fn strokeWidth(p: Page) ?f32 {
        const t = p.transform();
        const scale = @sqrt(@abs(t.sx * t.sy));
        return if (@abs(scale - 1) <= 1e-6) null else @floatCast(scale);
    }
};

pub const Options = struct {
    /// The PNG file to embed below the paths.
    source: ?[]const u8,
    /// No Inkscape-specific elements and attributes.
    plain: bool,
    /// Name of the traced file, for sodipodi:docname.
    name: []const u8,
};

/// Write the document as Inkscape 1.1 saves it, down to the object ids.
pub fn write(w: *Writer, page: Page, layers: []const trace.Layer, options: Options) !void {
    const width = page.width;
    const height = page.height;
    try w.writeAll(
        \\<?xml version="1.0" encoding="UTF-8" standalone="no"?>
        \\<!-- Created with Inkscape (http://www.inkscape.org/) -->
        \\
        \\<svg
        \\   version="1.1"
        \\   id="svg2"
        \\
    );
    // Inkscape keeps the page size in single precision.
    const page_w = num(@as(f32, @floatCast(width)));
    const page_h = num(@as(f32, @floatCast(height)));
    try w.print("   width=\"{f}\"\n   height=\"{f}\"\n   viewBox=\"0 0 {f} {f}\"\n", .{
        page_w, page_h, page_w, page_h,
    });
    if (!options.plain) {
        try w.writeAll("   sodipodi:docname=\"");
        try writeEscaped(w, options.name);
        try w.writeAll(
            \\"
            \\   xmlns:inkscape="http://www.inkscape.org/namespaces/inkscape"
            \\   xmlns:sodipodi="http://sodipodi.sourceforge.net/DTD/sodipodi-0.dtd"
            \\
        );
    }
    if (options.source != null) try w.writeAll("   xmlns:xlink=\"http://www.w3.org/1999/xlink\"\n");
    try w.writeAll(
        \\   xmlns="http://www.w3.org/2000/svg"
        \\   xmlns:svg="http://www.w3.org/2000/svg">
        \\  <defs
        \\     id="defs6" />
        \\
    );
    if (options.plain) {
        try w.writeAll("  <g\n     id=\"g8\">\n");
    } else {
        try w.writeAll(
            \\  <sodipodi:namedview
            \\     id="namedview4"
            \\     pagecolor="#ffffff"
            \\     bordercolor="#666666"
            \\     borderopacity="1.0"
            \\     inkscape:pageshadow="2"
            \\     inkscape:pageopacity="0.0"
            \\     inkscape:pagecheckerboard="0" />
            \\  <g
            \\     inkscape:groupmode="layer"
            \\     inkscape:label="Image"
            \\     id="g8">
            \\
        );
    }
    if (options.source) |source| {
        try w.print("    <image\n       width=\"{f}\"\n       height=\"{f}\"\n", .{ num(width), num(height) });
        try w.writeAll(
            \\       preserveAspectRatio="none"
            \\       style="image-rendering:optimizeSpeed"
            \\       xlink:href="data:image/png;base64,
        );
        try writeBase64(w, source);
        try w.writeAll("\"\n       id=\"image10\" />\n");
    }

    // The brightest layer goes to the bottom, so it comes first.
    const grouped = layers.len > 1;
    if (grouped) try w.writeAll("    <g\n       id=\"g12\">\n");
    const indent = if (grouped) "      " else "    ";
    const first_id: usize = if (grouped) 14 else 12;
    var stroke_buf: [48]u8 = undefined;
    const stroke = if (page.strokeWidth()) |v| blk: {
        var number_buf: [32]u8 = undefined;
        break :blk std.fmt.bufPrint(&stroke_buf, ";stroke-width:{s}", .{printG(&number_buf, v, 6)}) catch unreachable;
    } else "";
    var i = layers.len;
    while (i > 0) {
        i -= 1;
        const l = layers[i];
        try w.print("{s}<path\n{s}   style=\"fill:#{x:0>2}{x:0>2}{x:0>2}{s}\"\n{s}   d=\"", .{
            indent, indent, l.color.r, l.color.g, l.color.b, stroke, indent,
        });
        try w.writeAll(l.d);
        try w.print("\"\n{s}   id=\"path{d}\" />\n", .{ indent, first_id + 2 * i });
    }
    if (grouped) try w.writeAll("    </g>\n");
    try w.writeAll("  </g>\n</svg>\n");
}

const Number = struct {
    value: f64,

    pub fn format(n: Number, w: *Writer) Writer.Error!void {
        var buf: [32]u8 = undefined;
        try w.writeAll(printG(&buf, n.value, 8));
    }
};

fn num(value: f64) Number {
    return .{ .value = value };
}

/// Like printf("%.*g", precision, value), for the sizes a page can have:
/// 0 < value < 10^precision, precision <= 8.
fn printG(buf: []u8, value: f64, precision: u4) []const u8 {
    const v: f128 = value;
    const limit = std.math.pow(u32, 10, precision);
    const least = @as(f128, @floatFromInt(limit / 10)) - 0.5;
    var exponent: i32 = precision - 1;
    var unit: f128 = 1; // 10^(precision - 1 - exponent)
    while (v * unit < least) : (exponent -= 1) unit *= 10;
    const scaled = v * unit;
    var digits: u32 = @trunc(scaled);
    const rest = scaled - @as(f128, @floatFromInt(digits));
    if (rest > 0.5 or (rest == 0.5 and digits % 2 == 1)) digits += 1;
    if (digits == limit) {
        digits = limit / 10;
        exponent += 1;
    }
    var text_buf: [8]u8 = undefined;
    const text = std.mem.trimEnd(u8, std.fmt.bufPrint(&text_buf, "{d}", .{digits}) catch unreachable, "0");
    var w: Writer = .fixed(buf);
    if (exponent < -4) {
        const dot = if (text.len > 1) "." else "";
        w.print("{c}{s}{s}e-{d:0>2}", .{ text[0], dot, text[1..], @abs(exponent) }) catch unreachable;
    } else if (exponent < 0) {
        w.writeAll("0.") catch unreachable;
        w.splatByteAll('0', @intCast(-exponent - 1)) catch unreachable;
        w.writeAll(text) catch unreachable;
    } else {
        const whole: usize = @intCast(exponent + 1);
        for (0..@max(whole, text.len)) |i| {
            if (i == whole) w.writeByte('.') catch unreachable;
            w.writeByte(if (i < text.len) text[i] else '0') catch unreachable;
        }
    }
    return w.buffered();
}

fn writeEscaped(w: *Writer, text: []const u8) !void {
    for (text) |c| switch (c) {
        '"' => try w.writeAll("&quot;"),
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        else => try w.writeByte(c),
    };
}

/// Base64 with GLib's line breaks: after every 76 characters and at the end.
fn writeBase64(w: *Writer, data: []const u8) !void {
    const encoder = std.base64.standard.Encoder;
    var i: usize = 0;
    var buf: [76]u8 = undefined;
    while (i < data.len) {
        const n = @min(57, data.len - i);
        try w.writeAll(encoder.encode(&buf, data[i..][0..n]));
        if (n == 57) try w.writeByte('\n');
        i += n;
    }
    try w.writeByte('\n');
}

test "base64 like GLib" {
    const input: [58]u8 = @splat('a');
    var line: [76]u8 = undefined;
    for (&line, 0..) |*c, i| c.* = "YWFh"[i % 4];
    var buf: [200]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try writeBase64(&w, input[0..57]);
    try std.testing.expectEqualStrings(&line, w.buffered()[0..76]);
    try std.testing.expectEqualStrings("\n\n", w.buffered()[76..]);
    w.end = 0;
    try writeBase64(&w, &input);
    try std.testing.expectEqualStrings("\nYQ==\n", w.buffered()[76..]);
}

test printG {
    const cases = [_]struct { f64, []const u8 }{
        .{ 1.3333334, "1.33333" }, .{ 0.32, "0.32" },        .{ 96, "96" },
        .{ 10, "10" },             .{ 1.1547005, "1.1547" }, .{ 0.00012345678, "0.000123457" },
        .{ 1.7e-6, "1.7e-06" },    .{ 0.9999999, "1" },      .{ 13.714286, "13.7143" },
        .{ 2e-5, "2e-05" },        .{ 0.1, "0.1" },
    };
    for (cases) |c| {
        var buf: [32]u8 = undefined;
        try std.testing.expectEqualStrings(c[1], printG(&buf, c[0], 6));
    }
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0.0023999929", printG(&buf, 0.0023999929, 8));
    try std.testing.expectEqualStrings("62914560", printG(&buf, 65536 * 960, 8));
    try std.testing.expectEqualStrings("200", printG(&buf, 200, 8));
}
