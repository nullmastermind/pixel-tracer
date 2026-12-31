# Comparing with the original

`probe/` checks the program against inkscape-for-trace on random images: all PNG
color types and depths, interlacing, transparency, resolutions and random
settings. A case passes only if the whole SVG files are equal.

    probe/corpus.py       writes random images and settings
    probe/reference.sh    traces them with Inkscape, inside the container
    probe/compare.py      traces them with pixel-tracer and compares
    probe/Dockerfile      builds Inkscape, plain and patched
    probe/demo/           example pictures with their results

Needs Docker, and Python with numpy. The first build compiles Inkscape and takes
a while.

    docker build -t ink-oracle probe
    docker run -d --name ink-run -v "$PWD/work:/t" -v "$PWD/probe:/p" ink-oracle sleep infinity

    zig build -Doptimize=ReleaseFast
    python probe/corpus.py work/a 1 200          # folder, seed, number of images
    docker exec ink-run bash /p/reference.sh /t/a 8 inkscape-patched
    python probe/compare.py work/a

In Git Bash on Windows, run `export MSYS_NO_PATHCONV=1` before the docker
commands.

`inkscape-patched` differs in one line from the original: it does not read
uninitialized palette entries. With the plain `inkscape` some images differ, see
"Differences from Inkscape" in the README. An image that takes Inkscape more than
5 minutes is skipped; `docker exec -e LIMIT=3000 ...` raises that.

## When something differs

The skill in `.claude/skills/fix-mismatch` leads from a differing image to the
cause. Faults that were fixed stay in `probe/regress`, with the original's
output, so this needs no Docker:

    python probe/compare.py probe/regress

The folder appears with the first such fault.

## Last results

31 December 2026, commit `2f99424` against `inkscape-patched`:

- 1500 random images up to 200x200 (seeds 1 to 6): all equal.
- 8 large images, up to 4096x2160, one with 7.6 million nodes: all equal.
- The 5 demo pictures: all equal.
- 2300 damaged PNG files with the bounds and overflow checks on (ReleaseSafe): no
  crash.
