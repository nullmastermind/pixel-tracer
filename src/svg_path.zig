//! SVG path data, written exactly like Inkscape does it (src/svg/path-string.*
//! and src/svg/svg-length.cpp): 8 significant digits, and for each run of
//! commands whichever of the absolute or relative form is shorter.
const std = @import("std");
const Allocator = std.mem.Allocator;
const potrace = @import("potrace.zig");
const Point = potrace.DPoint;

const precision = 8;
const min_exponent = -8;

/// Powers of ten as glibc's pow() returns them: correctly rounded, and exact
/// for non-negative exponents.
const pow10_max = 22;
const pow10_table: [2 * pow10_max + 1]f64 = blk: {
    @setEvalBranchQuota(100000);
    var t: [2 * pow10_max + 1]f64 = undefined;
    for (&t, 0..) |*e, i| {
        const text = std.fmt.comptimePrint("1e{d}", .{@as(i32, i) - pow10_max});
        e.* = std.fmt.parseFloat(f64, text) catch unreachable;
    }
    break :blk t;
};

fn pow10(e: i32) f64 {
    if (e < -pow10_max or e > pow10_max) return std.math.pow(f64, 10, @floatFromInt(e));
    return pow10_table[@intCast(e + pow10_max)];
}

/// `(int)floor(log10(v))` for v > 0, as computed with doubles: a value within
/// rounding distance below a power of ten counts as that power.
fn floorLog10(v: f64) i32 {
    const bits: u64 = @bitCast(v);
    const e2 = @as(i32, @intCast(bits >> 52 & 0x7ff)) - 1023;
    var k = (e2 * 1233) >> 12;
    if (k <= -pow10_max or k >= pow10_max - 1) return @trunc(@floor(@log10(v)));
    while (v >= log10Threshold(k + 1)) k += 1;
    while (v < log10Threshold(k)) k -= 1;
    return k;
}

fn log10Threshold(k: i32) f64 {
    return log10_threshold_table[@intCast(k + pow10_max)];
}

const log10_threshold_table: [2 * pow10_max + 1]f64 = @import("log10_thresholds.zig").table;

/// A decimal number: digits * 10^exp.
const Decimal = struct {
    negative: bool = false,
    digits: u64 = 0,
    exp: i32 = 0,

    /// Correctly rounded, like strtod().
    fn toFloat(d: Decimal) f64 {
        var v: f64 = undefined;
        if (d.digits < 1 << 53 and d.exp >= -22 and d.exp <= 22) {
            v = @floatFromInt(d.digits);
            // Both operands are exact, so this rounds once.
            v = if (d.exp < 0) v / pow10_table[@intCast(pow10_max - d.exp)] else v * pow10_table[@intCast(pow10_max + d.exp)];
        } else {
            var buf: [40]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{d}e{d}", .{ d.digits, d.exp }) catch unreachable;
            v = std.fmt.parseFloat(f64, text) catch unreachable;
        }
        return if (d.negative) -v else v;
    }
};

pub const max_number_len = 40;

/// sp_svg_number_write_d
fn writeFixed(buf: []u8, value: f64, tprec: i32, dec: *Decimal) usize {
    var i: usize = 0;
    var val = value;
    if (val < 0.0) {
        buf[i] = '-';
        i += 1;
        val = -val;
        dec.negative = true;
    }
    const idigits: i32 = if (val >= 1.0) floorLog10(val) + 1 else 0;
    var fprec: i32 = @max(0, tprec - idigits);
    val += 0.5 / pow10(fprec);
    var dival = @floor(val);
    var fval = val - dival;

    const drop: i32 = @max(0, idigits - tprec);
    if (drop > 0) dival = @floor(dival / pow10(drop) + 0.5);
    var digits: u64 = @trunc(@min(dival, 4294967295.0));
    i += writeUint(buf[i..], digits);
    for (0..@intCast(drop)) |_| {
        buf[i] = '0';
        i += 1;
    }
    var end = i;
    dec.digits = digits;
    dec.exp = drop;
    if (fprec > 0 and fval > 0.0) {
        var exp = drop;
        buf[i] = '.';
        i += 1;
        while (true) {
            fval *= 10.0;
            const digit = @floor(fval);
            fval -= digit;
            const d: u8 = @trunc(digit);
            buf[i] = '0' + d;
            i += 1;
            digits = digits * 10 + d;
            exp -= 1;
            if (d != 0) {
                end = i;
                dec.digits = digits;
                dec.exp = exp;
            }
            fprec -= 1;
            if (fprec == 0 or !(fval > 0.0)) break;
        }
    }
    return end;
}

fn writeUint(buf: []u8, value: u64) usize {
    var tmp: [20]u8 = undefined;
    var n = tmp.len;
    var v = value;
    while (true) {
        n -= 1;
        tmp[n] = '0' + @as(u8, @intCast(v % 10));
        v /= 10;
        if (v == 0) break;
    }
    const text = tmp[n..];
    @memcpy(buf[0..text.len], text);
    return text.len;
}

/// sp_svg_number_write_de. Returns the length; `dec` gets the written value.
fn writeNumber(buf: []u8, value: f64, tprec: i32, min_exp: i32, dec: *Decimal) usize {
    dec.* = .{};
    const eval = if (value == 0.0) min_exp - 1 else floorLog10(@abs(value));
    if (eval < min_exp) {
        buf[0] = '0';
        return 1;
    }
    const without_exp = if (eval < 0) tprec - eval + 1 else if (eval + 1 < tprec) tprec + 1 else eval + 1;
    const with_exp = tprec + @as(i32, if (eval < 0) 4 else 3);
    if (without_exp <= with_exp) return writeFixed(buf, value, tprec, dec);

    const scaled = if (eval < 0) value * pow10(-eval) else value / pow10(eval);
    var i = writeFixed(buf, scaled, tprec, dec);
    dec.exp += eval;
    buf[i] = 'e';
    i += 1;
    if (eval < 0) {
        buf[i] = '-';
        i += 1;
    }
    return i + writeUint(buf[i..], @abs(eval));
}

/// Text of a number with the default precision, for attributes.
pub fn formatNumber(buf: *[max_number_len]u8, value: f64) []const u8 {
    var dec: Decimal = undefined;
    return buf[0..writeNumber(buf, value, precision, min_exponent, &dec)];
}

/// Inkscape::SVG::PathString with the "optimize" format.
pub const PathString = struct {
    gpa: Allocator,
    abs: State = .{},
    rel: State = .{},
    /// Text that is settled, before the tails in `abs` and `rel`.
    base: std.ArrayList(u8) = .empty,
    initial: Point = .{ .x = 0, .y = 0 },
    current: Point = .{ .x = 0, .y = 0 },

    const State = struct {
        str: std.ArrayList(u8) = .empty,
        switches: u32 = 0,
        prevop: u8 = 0,

        fn appendOp(s: *State, gpa: Allocator, name: u8) !void {
            if (s.prevop != 0) try s.str.append(gpa, ' ');
            try s.str.append(gpa, name);
            s.prevop = switch (name) {
                'M' => 'L',
                'm' => 'l',
                else => name,
            };
        }

        /// Reserve space for `n` separators and numbers.
        fn reserve(s: *State, gpa: Allocator, n: usize) !void {
            try s.str.ensureUnusedCapacity(gpa, n * (max_number_len + 1));
        }

        fn number(s: *State, value: f64, tprec: i32, min_exp: i32) f64 {
            var dec: Decimal = undefined;
            s.str.items.len += writeNumber(s.str.unusedCapacitySlice(), value, tprec, min_exp, &dec);
            return dec.toFloat();
        }

        fn relative(s: *State, v: f64, r: f64) void {
            const min_exp = min_exponent - precision + 1;
            if (r == 0) {
                _ = s.number(v, precision, min_exp);
            } else if (v == 0) {
                _ = s.number(-r, precision, min_exp);
            } else {
                // One past the last significant digit of the smaller number.
                const digits_end = floorLog10(@min(@abs(v), @abs(r))) - precision;
                const rounded = @floor((v - r) * pow10(-digits_end - 1) + 0.5);
                if (rounded == 0) {
                    s.str.appendAssumeCapacity('0');
                } else {
                    _ = s.number(v - r, floorLog10(@abs(rounded)) + 1, min_exp);
                }
            }
        }

        fn takeText(s: *State, gpa: Allocator, base: *std.ArrayList(u8)) !void {
            try base.appendSlice(gpa, s.str.items);
            s.str.clearRetainingCapacity();
        }
    };

    pub fn init(gpa: Allocator) PathString {
        return .{ .gpa = gpa };
    }

    pub fn deinit(p: *PathString) void {
        p.abs.str.deinit(p.gpa);
        p.rel.str.deinit(p.gpa);
        p.base.deinit(p.gpa);
    }

    pub fn reset(p: *PathString) void {
        p.abs.str.clearRetainingCapacity();
        p.rel.str.clearRetainingCapacity();
        p.base.clearRetainingCapacity();
        p.* = .{
            .gpa = p.gpa,
            .abs = .{ .str = p.abs.str },
            .rel = .{ .str = p.rel.str },
            .base = p.base,
        };
    }

    /// The whole path; valid until the next change. Ends the path.
    pub fn finish(p: *PathString) ![]const u8 {
        const a = p.abs.str.items.len;
        const r = p.rel.str.items.len;
        const use_abs = a < r or (a == r and p.abs.switches <= p.rel.switches);
        try p.base.appendSlice(p.gpa, if (use_abs) p.abs.str.items else p.rel.str.items);
        return p.base.items;
    }

    fn op(p: *PathString, comptime name: u8) !void {
        const rel_name = comptime std.ascii.toLower(name);
        var abs_repeated = p.abs.prevop == name;
        var rel_repeated = p.rel.prevop == rel_name;
        const abs_added: usize = if (abs_repeated) 0 else 2;
        const rel_added: usize = if (rel_repeated) 0 else 2;
        if (p.rel.str.items.len + 2 < p.abs.str.items.len + abs_added) {
            try p.rel.takeText(p.gpa, &p.base);
            p.abs.str.clearRetainingCapacity();
            p.abs.prevop = p.rel.prevop;
            p.abs.switches = p.rel.switches + 1;
            abs_repeated = false;
        } else if (p.abs.str.items.len + 2 < p.rel.str.items.len + rel_added) {
            try p.abs.takeText(p.gpa, &p.base);
            p.rel.str.clearRetainingCapacity();
            p.rel.prevop = p.abs.prevop;
            p.rel.switches = p.abs.switches;
            p.abs.switches += 1;
            rel_repeated = false;
        }
        if (!abs_repeated) try p.abs.appendOp(p.gpa, name);
        if (!rel_repeated) try p.rel.appendOp(p.gpa, rel_name);
    }

    fn point(p: *PathString, pt: Point) !Point {
        try p.abs.reserve(p.gpa, 2);
        try p.rel.reserve(p.gpa, 2);
        var rounded: Point = undefined;
        p.abs.str.appendAssumeCapacity(' ');
        rounded.x = p.abs.number(pt.x, precision, min_exponent);
        p.abs.str.appendAssumeCapacity(',');
        rounded.y = p.abs.number(pt.y, precision, min_exponent);
        p.rel.str.appendAssumeCapacity(' ');
        p.rel.relative(rounded.x, p.current.x);
        p.rel.str.appendAssumeCapacity(',');
        p.rel.relative(rounded.y, p.current.y);
        return rounded;
    }

    fn coordinate(p: *PathString, v: f64, current: *f64) !void {
        try p.abs.reserve(p.gpa, 1);
        try p.rel.reserve(p.gpa, 1);
        p.abs.str.appendAssumeCapacity(' ');
        const rounded = p.abs.number(v, precision, min_exponent);
        p.rel.str.appendAssumeCapacity(' ');
        p.rel.relative(rounded, current.*);
        current.* = rounded;
    }

    pub fn moveTo(p: *PathString, pt: Point) !void {
        try p.op('M');
        p.current = try p.point(pt);
        p.initial = p.current;
    }

    pub fn lineTo(p: *PathString, pt: Point) !void {
        try p.op('L');
        p.current = try p.point(pt);
    }

    pub fn horizontalTo(p: *PathString, x: f64) !void {
        try p.op('H');
        try p.coordinate(x, &p.current.x);
    }

    pub fn verticalTo(p: *PathString, y: f64) !void {
        try p.op('V');
        try p.coordinate(y, &p.current.y);
    }

    pub fn curveTo(p: *PathString, c0: Point, c1: Point, pt: Point) !void {
        try p.op('C');
        _ = try p.point(c0);
        _ = try p.point(c1);
        p.current = try p.point(pt);
    }

    pub fn closePath(p: *PathString) !void {
        try p.abs.appendOp(p.gpa, 'Z');
        try p.rel.appendOp(p.gpa, 'z');
        p.current = p.initial;
    }
};

/// Scaling and translation applied to the traced paths.
pub const Transform = struct {
    sx: f64 = 1,
    sy: f64 = 1,
    tx: f64 = 0,
    ty: f64 = 0,

    pub fn isIdentity(t: Transform) bool {
        return t.sx == 1 and t.sy == 1 and t.tx == 0 and t.ty == 0;
    }

    fn apply(t: Transform, p: Point) Point {
        return .{
            .x = p.x * t.sx + p.y * 0.0 + t.tx,
            .y = p.x * 0.0 + p.y * t.sy + t.ty,
        };
    }
};

/// Read path data written by `PathString`, transform it, and write it again.
/// Inkscape does this when it puts a traced path in the document: coordinates
/// get rounded twice, straight lines become H/V and a line that closes the
/// path is dropped.
pub fn rewrite(gpa: Allocator, out: *PathString, scratch: *std.ArrayList(Segment), text: []const u8, transform: Transform) !void {
    var i: usize = 0;
    var cmd: u8 = 0;
    var current: Point = .{ .x = 0, .y = 0 };
    var initial = current;
    var moveto_absolute = false;
    var absolute = false;
    const segs = scratch;
    segs.clearRetainingCapacity();

    while (true) {
        while (i < text.len and text[i] == ' ') i += 1;
        if (i == text.len) break;
        if (std.ascii.isAlphabetic(text[i])) {
            cmd = text[i];
            i += 1;
            if (cmd == 'Z' or cmd == 'z') {
                // Rounded relative coordinates may just miss the start point.
                if (segs.items.len > 0 and (!absolute or !moveto_absolute) and isNear(initial, current)) {
                    segs.items[segs.items.len - 1].end = initial;
                }
                try writeSubpath(out, initial, segs.items, transform);
                segs.clearRetainingCapacity();
                current = initial;
                continue;
            }
            absolute = std.ascii.isUpper(cmd);
            while (text[i] == ' ') i += 1;
        }
        const origin: Point = if (absolute) .{ .x = 0, .y = 0 } else current;
        switch (cmd) {
            'M', 'm' => {
                moveto_absolute = absolute;
                current = readPoint(text, &i, origin, absolute);
                initial = current;
                cmd = if (absolute) 'L' else 'l';
            },
            'L', 'l' => {
                current = readPoint(text, &i, origin, absolute);
                try segs.append(gpa, .{ .line = true, .c0 = current, .c1 = current, .end = current });
            },
            'H', 'h', 'V', 'v' => {
                const v = readNumber(text, &i);
                if (cmd == 'H' or cmd == 'h') current.x = v + origin.x else current.y = v + origin.y;
                try segs.append(gpa, .{ .line = true, .c0 = current, .c1 = current, .end = current });
            },
            'C', 'c' => {
                const c0 = readPoint(text, &i, origin, absolute);
                i += 1;
                const c1 = readPoint(text, &i, origin, absolute);
                i += 1;
                current = readPoint(text, &i, origin, absolute);
                try segs.append(gpa, .{ .line = false, .c0 = c0, .c1 = c1, .end = current });
            },
            else => unreachable,
        }
    }
}

pub const Segment = struct { line: bool, c0: Point, c1: Point, end: Point };

fn isNear(a: Point, b: Point) bool {
    const dx = @abs(a.x - b.x);
    const dy = @abs(a.y - b.y);
    if (dx == 0 or dy == 0) return @max(dx, dy) <= 1e-6;
    return @sqrt(dx * dx + dy * dy) <= 1e-6;
}

fn writeSubpath(out: *PathString, start: Point, segments: []const Segment, transform: Transform) !void {
    var segs = segments;
    if (segs.len > 0) {
        const last = segs[segs.len - 1];
        if (last.line and last.end.x == start.x and last.end.y == start.y) segs.len -= 1;
    }
    var current = transform.apply(start);
    try out.moveTo(current);
    for (segs) |s| {
        const end = transform.apply(s.end);
        if (!s.line) {
            try out.curveTo(transform.apply(s.c0), transform.apply(s.c1), end);
        } else if (current.x == end.x) {
            try out.verticalTo(end.y);
        } else if (current.y == end.y) {
            try out.horizontalTo(end.x);
        } else {
            try out.lineTo(end);
        }
        current = end;
    }
    try out.closePath();
}

fn readPoint(text: []const u8, i: *usize, origin: Point, absolute: bool) Point {
    const x = readNumber(text, i);
    i.* += 1; // the comma
    const y = readNumber(text, i);
    return if (absolute) .{ .x = x, .y = y } else .{ .x = x + origin.x, .y = y + origin.y };
}

fn readNumber(text: []const u8, pos: *usize) f64 {
    var i = pos.*;
    var d: Decimal = .{};
    if (text[i] == '-') {
        d.negative = true;
        i += 1;
    }
    var fraction = false;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '.') {
            fraction = true;
        } else if (std.ascii.isDigit(c)) {
            d.digits = d.digits * 10 + (c - '0');
            if (fraction) d.exp -= 1;
        } else break;
    }
    if (i < text.len and text[i] == 'e') {
        i += 1;
        const negative = text[i] == '-';
        if (negative) i += 1;
        var e: i32 = 0;
        while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) e = e * 10 + (text[i] - '0');
        d.exp += if (negative) -e else e;
    }
    pos.* = i;
    return d.toFloat();
}

test "numbers" {
    const cases = [_]struct { f64, []const u8 }{
        .{ 0, "0" },                  .{ 1, "1" },                     .{ -2.5, "-2.5" },
        .{ 1.0 / 3.0, "0.33333333" }, .{ 123.456789012, "123.45679" }, .{ 0.00012345678, "1.2345678e-4" },
        .{ 1e-9, "0" },               .{ 99999999, "99999999" },       .{ 0.5, "0.5" },
    };
    for (cases) |c| {
        var buf: [max_number_len]u8 = undefined;
        try std.testing.expectEqualStrings(c[1], formatNumber(&buf, c[0]));
    }
}

test "written value is what strtod reads back" {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    for (0..200000) |_| {
        const v = (random.float(f64) - 0.5) * pow10(random.intRangeAtMost(i32, -6, 6));
        var buf: [max_number_len]u8 = undefined;
        var dec: Decimal = undefined;
        const text = buf[0..writeNumber(&buf, v, random.intRangeAtMost(i32, 1, 16), -15, &dec)];
        try std.testing.expectEqual(try std.fmt.parseFloat(f64, text), dec.toFloat());
        var i: usize = 0;
        try std.testing.expectEqual(dec.toFloat(), readNumber(text, &i));
        try std.testing.expectEqual(text.len, i);
    }
}
