const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const cli = @import("cli.zig");
const document = @import("document.zig");
const png = @import("png.zig");
const trace = @import("trace.zig");

/// Unlimited, but a larger file cannot be an image within the size limits.
const max_file_size: Io.Limit = .limited(4 << 30);

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const gpa = std.heap.smp_allocator;

    var stderr_buffer: [1024]u8 = undefined;
    var stderr_writer: Io.File.Writer = .initStreaming(standard(.stderr()), io, &stderr_buffer);
    const stderr = &stderr_writer.interface;
    defer stderr.flush() catch {};

    const args = try init.minimal.args.toSlice(arena);
    const options = switch (try cli.parse(arena, args[1..])) {
        .run => |o| o,
        .help => {
            try standard(.stdout()).writeStreamingAll(io, cli.usage);
            return 0;
        },
        .invalid => |message| {
            try stderr.print("pixel-tracer: {s}\nTry 'pixel-tracer --help'.\n", .{message});
            return 2;
        },
    };

    const file = readInput(gpa, io, options.input) catch |err| {
        try stderr.print("pixel-tracer: cannot read '{s}': {t}\n", .{ options.input, err });
        return 1;
    };
    defer gpa.free(file);

    const image = png.decode(gpa, file) catch |err| {
        try stderr.print("pixel-tracer: '{s}': {s}\n", .{ options.input, switch (err) {
            error.NotPng => "not a PNG file",
            error.PngTruncated => "the PNG file is truncated",
            error.PngCorrupt, error.PngBadChecksum => "the PNG file is damaged",
            error.PngUnsupported => "the PNG file has an unknown critical chunk",
            error.PngTooLarge => "the image is too large (limit: 65535 pixels per side, 2^29 in total)",
            error.OutOfMemory => "out of memory",
        } });
        return 1;
    };
    defer image.deinit(gpa);

    const page: document.Page = .init(image);
    const result = try trace.trace(gpa, image.pixels, image.width, image.height, page.transform(), options.trace);
    defer result.deinit(gpa);
    if (result.layers.len == 0) {
        try stderr.print("pixel-tracer: tracing produced no paths\n", .{});
    }

    var svg: std.Io.Writer.Allocating = .init(gpa);
    defer svg.deinit();
    try document.write(&svg.writer, page, result.layers, .{
        .source = if (options.embed_image) file else null,
        .plain = options.plain,
        .name = std.fs.path.basename(options.input),
    });

    if (std.mem.eql(u8, options.output, "-")) {
        standard(.stdout()).writeStreamingAll(io, svg.written()) catch |err| {
            try stderr.print("pixel-tracer: cannot write the output: {t}\n", .{err});
            return 1;
        };
    } else {
        Io.Dir.cwd().writeFile(io, .{ .sub_path = options.output, .data = svg.written() }) catch |err| {
            try stderr.print("pixel-tracer: cannot write '{s}': {t}\n", .{ options.output, err });
            return 1;
        };
    }

    if (!options.quiet) {
        var nodes: usize = 0;
        for (result.layers) |l| nodes += l.nodes;
        try stderr.print("Done. {d} nodes created in {d} path(s)\n", .{ nodes, result.layers.len });
    }
    return 0;
}

/// Windows only: pipes may be overlapped (those of Git Bash are), which std
/// has to be told about.
fn standard(file: Io.File) Io.File {
    var f = file;
    if (builtin.os.tag == .windows) {
        const windows = std.os.windows;
        var iosb: windows.IO_STATUS_BLOCK = undefined;
        var mode: windows.FILE.MODE = undefined;
        const status = windows.ntdll.NtQueryInformationFile(f.handle, &iosb, &mode, @sizeOf(windows.FILE.MODE), .Mode);
        f.flags.nonblocking = status == .SUCCESS and mode.IO == .ASYNCHRONOUS;
    }
    return f;
}

fn readInput(gpa: std.mem.Allocator, io: Io, path: []const u8) ![]u8 {
    if (!std.mem.eql(u8, path, "-")) return Io.Dir.cwd().readFileAlloc(io, path, gpa, max_file_size);
    var buffer: [64 * 1024]u8 = undefined;
    var reader = standard(.stdin()).readerStreaming(io, &buffer);
    return reader.interface.allocRemaining(gpa, max_file_size);
}

test {
    _ = cli;
    _ = document;
    _ = png;
    _ = trace;
}
