---
name: fix-mismatch
description: Find and fix a mismatch between pixel-tracer's SVG and the original Inkscape trace. Use when a probe case is not "same", or when the user says a trace is wrong or unlike Inkscape's.
argument-hint: <image or probe folder> [settings]
---

A **mismatch** is one image and one set of settings for which pixel-tracer and the **oracle** write different bytes. The oracle is `inkscape-patched` in the `ink-run` container; `docs/probe.md` has the commands to build it and to trace and compare a folder. It decides what is right, also where its output looks odd.

Work in `work/`, which git ignores. A **case folder** is `<name>.png` files plus a `cases.txt` with one `<name> <settings>` per line.

## 1. Go red

Get the exact image and settings; a screenshot or a re-saved image can lack the fault. If settings are missing, use the defaults in the README and say so.

Two ways to a reference, and the first needs no Docker:

- **Did it ever match?** `docs/probe.md`, "Last results", names the last commit found equal to the oracle. Build it in a temporary `git worktree` and trace the case with it. If its output differs from today's, the mismatch is a regression: `git bisect` names the commit. Its output, saved as `<name>.ref.svg`, then serves as the reference for `probe/compare.py` in every step below.
- **Never matched, or unclear:** use the oracle. If the image is missing, start its build in the background at once (about 15 minutes) and read the code meanwhile.

Trace the case with the plain `inkscape` as well, in a second folder. The outcome picks the way:

| pixel-tracer equals | Verdict |
|---|---|
| neither | a mismatch: go on |
| `inkscape-patched` only | the palette bug of the original (README, "Differences from Inkscape") |
| both | the original draws it this way (README, "Good to know") |
| both, but not a file the user has | their Inkscape differs from the oracle: ask for its version, and whether that file came from the same PNG and settings |

For the last three, report the verdict with its evidence and stop: the program is right as it is.

Done when `python probe/compare.py <case folder>` prints this mismatch, or a verdict ends the work.

## 2. Locate

    python .claude/skills/fix-mismatch/scripts/variants.py <image.png> <settings> <new folder>

This writes the case again with one thing simplified at a time: `no-density`, `rgba8` (re-encoded), `opaque`, one setting changed, or a quarter of the picture. Trace the folder with the reference, then compare. The variants that turn **green** (are not listed) point at the stage:

| compare.py says | Green variants | Look in |
|---|---|---|
| any | `rgba8` | `png.zig`: color type, depth, tRNS, interlace |
| any | `opaque` only | `onWhite` in `trace.zig` |
| any | `smooth-false` | `gaussian` in `quantize.zig` |
| `colors differ` | nothing in particular | `quantize.zig`: the tree, the palette, its order |
| `colors differ`, and only `stroke-width` is unequal | `no-density` | `document.zig` |
| `document differs` | `no-density` | `Page` in `document.zig` |
| `paths differ` | `no-density` | the scaling: `Page`, `Transform`, the extra rewrite in `trace.zig` |
| `paths differ` | `optimize-0`, `corners-0` | `optiCurve`, `smooth` in `potrace.zig` |
| `paths differ` in shape | `scans-1` | which color each pixel gets: `nearest`, `fillBitmap` |
| `paths differ` in last digits, or `C` against `c` | few | number and command writing in `svg_path.zig` |

`scans-1` and small crops also turn green by having too little in them to go wrong, so weigh several variants together.

**Minimise**: run the script again on the smallest variant that is still red, until every new crop is green. The last crop is small enough to follow by hand.

Done when you can name one function, and have one minimal red case.

## 3. Find the cause

Read the original of that function next to ours. In the container the sources are in `/src/src`:

| Ours | Original |
|---|---|
| `quantize.zig` | `trace/quantize.cpp`, `trace/filterset.cpp` |
| `trace.zig` | `trace/potrace/inkscape-potrace.cpp`, `trace/imagemap-gdk.cpp`, `trace/trace.cpp` |
| `potrace.zig` | potrace 1.16: `apt-get source potrace` in the container |
| `svg_path.zig` | `svg/path-string.cpp`, `svg/svg-path.cpp`, and the 2geom path parser |
| `document.zig` | `extension/internal/gdkpixbuf-input.cpp`, `image-resolution.cpp`, `svg/stringstream.cpp`, `object/sp-image.cpp` |

The usual causes: `float` where we have `f64`, integer division or truncation, an order of floating point operations, a value that went through text, and a tie decided by sort order.

Then prove it by printing the same intermediate value on both sides for the minimal case, up to the first unequal one. For the oracle, add a `fprintf(stderr, "%.17g\n", …)`, run `ninja lib/libinkscape_base.so` in `/src/build` (seconds), and put the library in a folder of its own, used as `/usr/local/bin/inkscape-patched` uses `/opt/patched`. `/src` holds the patched source.

Done when you can quote the line of the original that makes the difference, and show the two unequal values. A change that turns the case green without that has fitted one image.

## 4. Fix and pin

Do in Zig what that line does, with its types and order of operations, and a comment on why where it looks odd.

Pin the case so that it is checked without Docker: put the minimal PNG, its line in `cases.txt`, and the oracle's `<name>.ref.svg` in `probe/regress/`. If the image came from the user, pin a crop or a made-up image with the same fault, unless they agree to publish theirs. Where the fault sits in one small function, add a unit test too.

The random images missed this fault. Extend `probe/corpus.py` so that they can hit it, and check that they do: with the fix taken out, a new corpus goes red.

Done when the pinned case and a unit test, if any, are red without the fix and green with it.

## 5. Prove

All of these, on the final code:

- `zig build test`
- `python probe/compare.py probe/regress`
- the user's original case, whole
- `probe/demo/run.sh` leaves `git status` clean, or changes only what the fix explains
- 400 random images from two seeds not used before, against the oracle
- the time for a large image, before and after

Then bring `docs/probe.md`, "Last results", up to date, and add the habit to `docs/internals.md` if it is a new one.

Done when every line above has run and passed. A new mismatch among the random images starts again at step 1.

## 6. Report

Tell the user, in their language: what was wrong and which images it affected, the line of the original that settles it, and what was run to prove the fix. Name whatever could not be run.
