#!/bin/bash
# Trace the pictures in in/ to out/ with pixel-tracer: run.sh [pixel-tracer]
cd "$(dirname "$0")" || exit 1
exe=${1:-../../zig-out/bin/pixel-tracer}
mkdir -p out
trace() { echo "$*"; "$exe" --no-image "$@" || exit 1; }
trace in/cards.png out/cards.svg
trace in/mushroom.png out/mushroom.svg
trace in/logo.png out/logo.svg
trace in/sunset.png out/sunset.svg
trace --scans 8 --smooth --keep-background in/sunset.png out/sunset-8.svg
