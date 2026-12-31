---
name: trace-remaster
description: Trace an image with pixel-tracer, then remaster the result into a detailed, clean SVG.
argument-hint: <image> [wishes]
disable-model-invocation: true
---

Input: $ARGUMENTS (an image path, then any wishes; ask for the path if it is missing).

**Remaster** the image, as a studio remasters an old game sprite: the composition, poses and palette stay, and every part gains the form, material and light that the source had no pixels for. The bar is `probe/demo/in/cards.png` → `probe/demo/out/cards-hd.svg`. A flat, tidied copy of the pixels falls short of it.

The files come out beside the input unless the user names a place: `<name>.svg` (the trace), `<name>-hd.svg` (the remaster), and `<name>-grid.png` when the pixel grid needed repair. When a name is taken, pick a free one. Scratch files go in a temp directory, except the generator script (step 4).

## 1. Grid

Pixel art that was resized by a fraction, blurred, saved as JPEG or generated has an **off-grid** lattice: cells of uneven size, with smeared edges. The tracer would follow every flaw, so repair it first:

    python .claude/skills/trace-remaster/scripts/regrid.py <image> <name>-grid.png

Look at the image as well, since the verdict only measures edges:

- `off-grid`, and it is pixel art: compare the two with `compare.py <image.png> <sheet.png> <name>-grid.png`. When every detail came through, the repaired file is **the image** in all later steps. Otherwise rerun with `--cell`.
- `off-grid`, but it is a photo, logo or painting: delete the repaired file and keep the original.
- `native` or `on-grid`: keep the original. When you can see blocks that the verdict missed, measure one on a crop and rerun with `--cell`.

Art that mixes several pixel sizes has no single grid; use the size of the finest detail that matters.

Done when the image you will trace is one whose cells you have seen to be even, or is not pixel art.

## 2. Trace

Run `zig-out/bin/pixel-tracer --no-image <image> <name>.svg`, building it first if it is missing (README, Build). The tracer and `compare.py` read PNG only, so convert other formats into the temp directory.

Then make the first sheet, and open it:

    python .claude/skills/trace-remaster/scripts/compare.py <image.png> <sheet.png> <name>.svg

The sheet is how you read a trace; the file itself runs to hundreds of KB of overlapping blobs.

Done when you have seen source and trace side by side.

## 3. Inventory

Zoom in with `--crop X,Y,W,H` until single art pixels are countable (in upscaled pixel art, one art pixel is a block of file pixels), and list every **part**, back to front: what the object is, its corner coordinates in source pixels, its colors, and what touches or covers it. Note the direction of the light.

Name each part as a real thing ("leather corner with a rivet", rather than "brown triangle"), because the name is what tells you which detail belongs there. Where the pixels allow several readings, lettering above all, pick the likeliest and mark it as a **guess**.

Backdrop, light rim and the shadow cast on the backdrop are left out of the remaster, unless the user wants them; shadows of one part on another stay.

Done when every cluster of pixels belongs to a part or to the backdrop.

## 4. Remaster

Choose per part what the trace is worth. Where its contour is smooth and true, as in logos and larger art, lift that path and build on it. Where it is a blur of blobs, as in small sprites, draw the part anew from the inventory coordinates.

Set the viewBox to the source size times a round factor (56x56 → `0 0 560 560`), so inventory coordinates carry over. Write the SVG from a generator script, `work/<name>/gen.py` (git ignores `work/`): page edges, stitches and grain come from seeded loops, and later fixes are one-line edits, also in a later session.

Give each part all four:

- **Form**: gradients that turn it round or give it thickness, following the one light direction.
- **Material**: what its surface is made of, such as grain, sheets, stitches, brush marks, wear.
- **Edge**: an outline in keeping with the source's, a rim light on the lit side, a contact shadow where it meets its neighbour.
- **Feature**: the detail a real one has, such as fingers on a hand or ribs on a spine.

Keep it portable: paths, gradients, clipPaths and `<use>`, with lettering drawn as paths. Large soft shadows are gradients; small ones are 8 to 20 offset copies at 3% to 8% opacity, since fainter layers shift the hue in Chrome. Reuse repeated shapes through `<use>`: the cards example is 51 KB. Group parts under readable `id`s.

Done when every inventory part is drawn with its four.

## 5. Compare

Render a sheet of source and remaster, then crops of every part, and look at each. Repeat `--crop` to put several on one sheet; add `--no-source` where position is already settled. Fix and render again until a full round shows none of these:

- a part missing, or off its source position or pose
- a part that still reads as flat next to its neighbours
- gaps at joints (wrists, corners), slivers between adjacent tones, shapes poking out of their outline
- glows with a visible edge, shadows in visible steps
- on the small white and black previews: a light rim, or a silhouette that no longer reads

Done when one round, rendered after the last edit, covers every part of every distinct drawing and needs no fix. An edit during the round, however small, starts a new one.

## 6. Hand over

Tell the user where the files and the generator script are, whether the grid was repaired and from what cell size, which details you invented, and each guess, so they can correct it.
