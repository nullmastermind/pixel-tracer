# How it works

    png.zig        file -> RGBA pixels
    trace.zig      blend with white, run the steps below, one thread per CPU
    quantize.zig   optional blur, reduce to at most 256 colors
    potrace.zig    one black and white bitmap per color -> smooth curves
    svg_path.zig   curves -> path data
    document.zig   the SVG file around the paths
    cli.zig        options, including the Inkscape form
    main.zig       reading, writing, messages

The colors are sorted from dark to bright. When stacking, the bitmap of a color
also has all darker pixels, so each layer lies under the darker ones and there
are no gaps. The file has the brightest layer first, at the bottom.

## Why it is faster

- No start of a desktop application, no document tree, no undo history.
- The octree is built from a histogram of the colors, not from one tree per
  pixel. The resulting palette is the same.
- The layers are traced in parallel. They do not depend on each other, so the
  number of threads does not change the result.

## What has to stay as it is

The output equals Inkscape's to the byte. That needs some things that look odd
in the code:

- **Order of floating point operations** in `potrace.zig` is that of potrace
  1.16. Reordering changes last digits.
- **`corners` and `optimize` are read in single precision**, so 0.20 is
  0.200000003.
- **Path data goes through text more than once.** Inkscape writes the traced
  path with 8 digits, reads it back and writes it again, which rounds twice.
  If the image is scaled it does so a third time. `svg_path.rewrite` is this step.
- **Absolute or relative commands**: Inkscape writes both and keeps the shorter.
- **`log10_thresholds.zig`** holds the values at which glibc's `log10` reaches the
  next whole number, which decides how many digits are written.
- **Image and page size** are kept in single precision, so a width of 3.2 can
  appear as 3.2000001.
- **Resolution** comes from the `pHYs` chunk in whole dpi. If that gives nothing,
  Inkscape asks ImageMagick, which returns the raw numbers. A chunk without a
  unit and with the values 1 and 1 therefore scales the picture by 96.
- **`stroke-width`** appears on scaled paths. They have no stroke, so it has no
  effect.
