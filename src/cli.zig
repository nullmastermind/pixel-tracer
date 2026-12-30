//! Command line: own options, plus the Inkscape form it replaces.
const std = @import("std");
const Allocator = std.mem.Allocator;
const trace = @import("trace.zig");

pub const usage =
    \\Usage: pixel-tracer [options] <input.png> [output.svg]
    \\
    \\Trace a PNG image to a multi-color SVG, with the same result as the
    \\"selection-trace" action of inkscape-for-trace.
    \\
    \\  -o, --output <file>    output file, "-" for stdout
    \\                         (default: the input name with .svg)
    \\  -s, --scans <1-256>    number of colors (default 256)
    \\      --smooth           blur before reducing the colors
    \\      --no-stack         tile the layers instead of stacking them
    \\      --keep-background  keep the last (brightest) layer
    \\      --speckles <n>     drop spots of up to n pixels (default 4)
    \\      --corners <f>      corner smoothing, 0 to 1.34 (default 1.0)
    \\      --optimize <f>     path optimization tolerance (default 0.2)
    \\      --no-image         leave out the original image that Inkscape
    \\                         keeps underneath the traced paths
    \\      --plain            leave out Inkscape's own metadata
    \\  -j, --threads <n>      number of threads (default: one per CPU)
    \\  -q, --quiet            no summary on stderr
    \\  -h, --help             show this help
    \\
    \\Inkscape's command line works too:
    \\
    \\  pixel-tracer --headless --actions="select-all;selection-trace:256,false,\
    \\  true,true,4,1.0,0.20;export-filename:output.svg;export-do;" input.png
    \\
    \\The values of selection-trace are: scans, smooth, stack, remove
    \\background, speckles, corners, optimize.
    \\
;

pub const Options = struct {
    input: []const u8 = "",
    output: []const u8 = "",
    embed_image: bool = true,
    plain: bool = false,
    quiet: bool = false,
    trace: trace.Options = .{ .potrace = .{ .turdsize = 4 } },
};

pub const Parsed = union(enum) {
    run: Options,
    help,
    invalid: []const u8,
};

const Parser = struct {
    arena: Allocator,
    args: []const [:0]const u8,
    index: usize = 0,
    message: []const u8 = "",

    fn fail(p: *Parser, comptime fmt: []const u8, args: anytype) error{ Invalid, OutOfMemory } {
        p.message = try std.fmt.allocPrint(p.arena, fmt, args);
        return error.Invalid;
    }

    fn int(p: *Parser, comptime T: type, name: []const u8, text: []const u8, min: T, max: T) !T {
        const v = std.fmt.parseInt(T, trim(text), 10) catch null;
        if (v) |n| if (n >= min and n <= max) return n;
        return p.fail("{s}: '{s}' is not a whole number from {d} to {d}", .{ name, text, min, max });
    }

    /// Inkscape reads these in single precision, which shows in the result.
    fn float(p: *Parser, name: []const u8, text: []const u8) !f64 {
        const v = std.fmt.parseFloat(f32, trim(text)) catch null;
        if (v) |f| if (std.math.isFinite(f)) return f;
        return p.fail("{s}: '{s}' is not a number", .{ name, text });
    }

    fn boolean(p: *Parser, name: []const u8, text: []const u8) !bool {
        if (std.mem.eql(u8, trim(text), "true")) return true;
        if (std.mem.eql(u8, trim(text), "false")) return false;
        return p.fail("{s}: '{s}' is not true or false", .{ name, text });
    }

    fn selectionTrace(p: *Parser, text: []const u8, o: *trace.Options) !void {
        var values: [7][]const u8 = undefined;
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, text, ',');
        while (it.next()) |v| : (n += 1) {
            if (n < values.len) values[n] = v;
        }
        if (n < values.len) return p.fail("selection-trace requires 7 parameters: scans,smooth,stack,removeBackground,speckles,smoothCorners,optimize", .{});
        o.scans = try p.int(u16, "scans", values[0], 1, 256);
        o.smooth = try p.boolean("smooth", values[1]);
        o.stack = try p.boolean("stack", values[2]);
        o.remove_background = try p.boolean("removeBackground", values[3]);
        o.potrace.turdsize = try p.int(i32, "speckles", values[4], 0, std.math.maxInt(i32));
        o.potrace.alphamax = try p.float("smoothCorners", values[5]);
        o.potrace.opttolerance = try p.float("optimize", values[6]);
    }

    fn actions(p: *Parser, text: []const u8, o: *Options) !void {
        var traced = false;
        var exported = false;
        var it = std.mem.splitScalar(u8, text, ';');
        while (it.next()) |raw| {
            const action = trim(raw);
            if (action.len == 0) continue;
            const colon = std.mem.indexOfScalar(u8, action, ':');
            const name = trim(action[0 .. colon orelse action.len]);
            const value = if (colon) |c| trim(action[c + 1 ..]) else "";
            if (exported) {
                return p.fail("--actions: '{s}' after export-do is not supported", .{name});
            } else if (std.mem.eql(u8, name, "selection-trace")) {
                if (traced) return p.fail("--actions: only one selection-trace is supported", .{});
                try p.selectionTrace(value, &o.trace);
                traced = true;
            } else if (std.mem.eql(u8, name, "export-filename")) {
                if (!isSvgOutput(value)) return p.fail("export-filename: '{s}' does not end in .svg", .{value});
                o.output = value;
            } else if (std.mem.eql(u8, name, "export-plain-svg")) {
                o.plain = if (value.len == 0) true else try p.boolean(name, value);
            } else if (std.mem.eql(u8, name, "export-do")) {
                exported = true;
            } else if (std.mem.eql(u8, name, "export-type")) {
                if (!std.mem.eql(u8, value, "svg")) return p.fail("export-type: only svg is supported", .{});
            } else if (!isOneOf(name, &.{ "select-all", "export-overwrite", "quit", "quit-inkscape" })) {
                return p.fail("--actions: '{s}' is not supported", .{name});
            }
        }
        if (!traced) return p.fail("--actions: selection-trace is missing", .{});
        if (!exported) return p.fail("--actions: export-do is missing", .{});
    }

    fn run(p: *Parser) !Parsed {
        var o: Options = .{};
        var only_files = false;
        while (p.index < p.args.len) {
            const arg = p.args[p.index];
            p.index += 1;
            if (only_files or arg.len < 2 or arg[0] != '-') {
                if (o.input.len == 0) {
                    o.input = arg;
                } else if (o.output.len == 0) {
                    o.output = arg;
                } else return p.fail("unexpected argument '{s}'", .{arg});
                continue;
            }
            if (std.mem.eql(u8, arg, "--")) {
                only_files = true;
                continue;
            }
            // --name=value or -nvalue
            const long = std.mem.startsWith(u8, arg, "--");
            const eq = if (long) std.mem.indexOfScalar(u8, arg, '=') else null;
            const name = if (long) arg[0 .. eq orelse arg.len] else arg[0..2];
            const attached: ?[]const u8 = if (eq) |e| arg[e + 1 ..] else if (name.len < arg.len) arg[name.len..] else null;
            if (flags.get(name)) |f| {
                if (attached != null) return p.fail("{s} does not take a value", .{name});
                switch (f) {
                    .help => return .help,
                    .headless => {},
                    .smooth => o.trace.smooth = true,
                    .no_stack => o.trace.stack = false,
                    .keep_background => o.trace.remove_background = false,
                    .no_image => o.embed_image = false,
                    .plain => o.plain = true,
                    .quiet => o.quiet = true,
                }
                continue;
            }
            const setting = settings.get(name) orelse return p.fail("unknown option '{s}'", .{name});
            const value = attached orelse blk: {
                if (p.index == p.args.len) return p.fail("{s} needs a value", .{name});
                defer p.index += 1;
                break :blk p.args[p.index];
            };
            switch (setting) {
                .output => o.output = value,
                .scans => o.trace.scans = try p.int(u16, name, value, 1, 256),
                .speckles => o.trace.potrace.turdsize = try p.int(i32, name, value, 0, std.math.maxInt(i32)),
                .corners => o.trace.potrace.alphamax = try p.float(name, value),
                .optimize => o.trace.potrace.opttolerance = try p.float(name, value),
                .threads => o.trace.threads = try p.int(usize, name, value, 0, 1024),
                .actions => try p.actions(value, &o),
            }
        }
        if (o.input.len == 0) return p.fail("no input file", .{});
        if (o.output.len == 0) {
            o.output = if (std.mem.eql(u8, o.input, "-")) "-" else blk: {
                const ext = std.fs.path.extension(o.input);
                break :blk try std.fmt.allocPrint(p.arena, "{s}.svg", .{o.input[0 .. o.input.len - ext.len]});
            };
        }
        return .{ .run = o };
    }
};

const Flag = enum { help, headless, smooth, no_stack, keep_background, no_image, plain, quiet };

const flags = std.StaticStringMap(Flag).initComptime(.{
    .{ "-h", .help },
    .{ "--help", .help },
    .{ "--headless", .headless },
    .{ "--smooth", .smooth },
    .{ "--no-stack", .no_stack },
    .{ "--keep-background", .keep_background },
    .{ "--no-image", .no_image },
    .{ "--plain", .plain },
    .{ "--export-plain-svg", .plain },
    .{ "-q", .quiet },
    .{ "--quiet", .quiet },
});

const Setting = enum { output, scans, speckles, corners, optimize, threads, actions };

const settings = std.StaticStringMap(Setting).initComptime(.{
    .{ "-o", .output },
    .{ "--output", .output },
    .{ "-s", .scans },
    .{ "--scans", .scans },
    .{ "--speckles", .speckles },
    .{ "--corners", .corners },
    .{ "--optimize", .optimize },
    .{ "-j", .threads },
    .{ "--threads", .threads },
    .{ "--actions", .actions },
});

pub fn parse(arena: Allocator, args: []const [:0]const u8) !Parsed {
    var parser: Parser = .{ .arena = arena, .args = args };
    return parser.run() catch |err| switch (err) {
        error.Invalid => .{ .invalid = parser.message },
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n");
}

fn isOneOf(name: []const u8, names: []const []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn isSvgOutput(path: []const u8) bool {
    return std.mem.eql(u8, path, "-") or std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".svg");
}

test "the Inkscape command line" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const o = (try parse(arena.allocator(), &.{
        "--headless",
        "--actions=select-all;selection-trace:256,false,true,true,2,1.0,0.20;export-filename:out.svg;export-do;",
        "in.png",
    })).run;
    try std.testing.expectEqualStrings("in.png", o.input);
    try std.testing.expectEqualStrings("out.svg", o.output);
    try std.testing.expectEqual(2, o.trace.potrace.turdsize);
    try std.testing.expectEqual(@as(f64, @as(f32, 0.2)), o.trace.potrace.opttolerance);
    try std.testing.expect(o.trace.stack and o.trace.remove_background and !o.trace.smooth);
}

test "own options" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o = (try parse(a, &.{ "dir.x/in.png", "-s16", "--no-stack", "--corners=0.5" })).run;
    try std.testing.expectEqualStrings("dir.x/in.svg", o.output);
    try std.testing.expectEqual(16, o.trace.scans);
    try std.testing.expectEqual(0.5, o.trace.potrace.alphamax);
    try std.testing.expect(!o.trace.stack);
    for ([_][]const [:0]const u8{
        &.{},                    &.{ "-s", "0", "a" }, &.{ "a", "--scans" },                        &.{ "a", "--nope" }, &.{ "a", "b", "c" },
        &.{ "a", "--smooth=1" }, &.{ "a", "-qx" },     &.{ "a", "--actions=select-all;export-do" },
    }) |args| {
        try std.testing.expect(try parse(a, args) == .invalid);
    }
}
