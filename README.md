# pixel-tracer

Turns a small or blocky PNG into a detailed, clean SVG. Open this repository in
[Claude Code](https://claude.com/claude-code) and run:

    /trace-remaster path/to/image.png

| | in | out |
|---|---|---|
| Sprite, 56x56 | <img src="probe/demo/in/cards.png" width="300"> | <img src="probe/demo/out/cards-hd.svg" width="300"> |
| Large pixels, 16x16 | <img src="probe/demo/in/mushroom.png" width="300"> | <img src="probe/demo/out/mushroom-hd.svg" width="300"> |
| Logo, 160x160 | <img src="probe/demo/in/logo.png" width="300"> | <img src="probe/demo/out/logo-hd.svg" width="300"> |
| Scene, 320x200 | <img src="probe/demo/in/sunset.png" width="300"> | <img src="probe/demo/out/sunset-hd.svg" width="300"> |

The skill traces the image with the program in this repository, studies the
trace beside the source, and then draws every part again with form, material and
light, comparing the two until they match. The result is a redrawing: details
that the source has no pixels for, such as the lettering on the book, are
Claude's reading of it. It ends with a list of them, so you can correct any.

## Use

1. Install [Claude Code](https://claude.com/claude-code), Zig 0.17.1, Python
   with `pip install numpy opencv-python pillow`, and Chrome or Edge.
2. Clone the repository and start Claude Code in it:

       git clone https://github.com/nullmastermind/pixel-tracer
       cd pixel-tracer
       claude

3. Type `/trace-remaster`, the path of the image, and any wishes:

       /trace-remaster art/sword.png keep the outline thin, no background

`<name>.svg` (the plain trace) and `<name>-hd.svg` (the remaster) are written
beside the image. To change something, just say so in the same session. Claude
builds the program itself when it is missing.

## The tracer

The program underneath is a command line tracer in plain Zig, without
dependencies. It replaces the `selection-trace` action of
[inkscape-for-trace](https://github.com/nullmastermind/inkscape-for-trace) and
writes the same file, byte for byte. You need it on its own only for that: a
plain trace follows the pixels as they are and gives soft edges a light rim, see
[cards.svg](probe/demo/out/cards.svg). `probe/demo/run.sh` writes the plain
traces of the pictures above.

### Speed

Both programs in the same Linux container, i9-11900K (8 cores, 16 threads),
settings `256,false,true,true,4,1.0,0.20`:

| Image | Nodes | Inkscape | pixel-tracer |
|---|---|---|---|
| 56x56 sprite | 15,076 | 0.40 s | 0.013 s |
| 1024x1024 pixel art | 76,681 | 1.1 s | 0.045 s |
| 1000x1000 photo-like | 2,763,798 | 35 s | 1.6 s |
| 2000x1500 photo-like | 7,620,600 | about 3.5 min | 4.7 s |

Peak memory for the third one: 1293 MB and 270 MB.

### Build

Needs Zig 0.17.1.

    zig build -Doptimize=ReleaseFast
    zig build test

The program is `zig-out/bin/pixel-tracer`. For Linux from another system, add
`-Dtarget=x86_64-linux-musl`; the result runs on any distribution.

### Command line

The Inkscape command works as it is, only the program name changes:

    pixel-tracer --headless \
      --actions="select-all;selection-trace:256,false,true,true,4,1.0,0.20;export-filename:output.svg;export-do;" \
      input.png

The short form of the same, as these are the defaults:

    pixel-tracer input.png output.svg

| Option | selection-trace value | Meaning |
|---|---|---|
| `-s`, `--scans <1-256>` | 1: 256 | number of colors |
| `--smooth` | 2: false | blur before reducing the colors |
| `--no-stack` | 3: true | tile the layers instead of stacking them, which can leave hairline gaps |
| `--keep-background` | 4: true | keep the brightest layer, which is dropped otherwise |
| `--speckles <n>` | 5: 4 | drop spots of up to n pixels |
| `--corners <f>` | 6: 1.0 | 0 keeps all corners, 1.34 rounds all |
| `--optimize <f>` | 7: 0.20 | tolerance for joining curves; 0 turns it off |
| `-o`, `--output <file>` | | output file, `-` for stdout |
| `--no-image` | | leave out the PNG that Inkscape keeps under the paths |
| `--plain` | | leave out Inkscape's own metadata |
| `-j`, `--threads <n>` | | number of threads, one per CPU by default |
| `-q`, `--quiet` | | no summary on stderr |

The input can be `-` for stdin. Exit status: 0 done, 1 the file cannot be read,
traced or written, 2 wrong command line.

Good to know:

- By default the SVG contains the original PNG below the paths, as Inkscape's
  does. Use `--no-image` for paths only, and a smaller file.
- With few colors the dropped "background" can be a visible part of the picture,
  such as the sun in [sunset-8.svg](probe/demo/out/sunset-8.svg). `--keep-background` prevents that.
- Transparent pixels are blended with white, so soft edges get a light rim.

### Differences from Inkscape

- Input is PNG only.
- When an image needs fewer colors than asked for, Inkscape compares pixels with
  uninitialized palette entries (`rgbMapQuantize` in `src/trace/quantize.cpp`).
  Pixels that happen to match one are lost, and which ones differs with the
  contents of the memory. pixel-tracer only uses the real entries. In a random
  test set this changed 24 of 200 images; the others are equal.
- Inkscape needs a display even with `--headless`; without one it writes an SVG
  with no paths. pixel-tracer does not.

## More

- [docs/internals.md](docs/internals.md): how it works, and which habits of
  Inkscape it copies.
- [docs/probe.md](docs/probe.md): how to compare it with the original.

## License

GPL-2.0-or-later (see [LICENSE](LICENSE)). The tracing code is a port to Zig,
made in 2026, of code under the same license:

- `src/potrace.zig`: potrace 1.16, Copyright (C) 2001-2019 Peter Selinger
- `src/quantize.zig`, `src/trace.zig`: Inkscape, Copyright (C) 2004-2006
  Bob Jamison, Stéphane Gimenez
- `src/svg_path.zig`: Inkscape, Copyright 2008 Jasper van de Gronde,
  2013 Tavmjong Bah, 2018 the Inkscape authors

The agent skills listed in `skills-lock.json`, in `.agents/skills` and copied to
`.claude/skills`, are from [mattpocock/skills](https://github.com/mattpocock/skills)
under the [MIT license](.agents/skills/LICENSE).
