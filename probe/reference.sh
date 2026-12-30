#!/bin/bash
# Runs inside the reference container: reference.sh <dir> [jobs] [inkscape]
# Traces every case of <dir>/cases.txt with Inkscape to <dir>/NNNN.ref.svg.
cd "$1" || exit 1
export INKSCAPE=${3:-inkscape}
# Without a display Inkscape fails to load the image and writes no paths.
export DISPLAY=:9
[ -e /tmp/.X11-unix/X9 ] || { Xvfb :9 -screen 0 640x480x24 >/dev/null 2>&1 & sleep 1; }
one() {
    export HOME; HOME=$(mktemp -d)
    timeout "${LIMIT:-300}" "$INKSCAPE" --headless \
        --actions="select-all;selection-trace:$2;export-filename:$PWD/$1.ref.svg;export-do;" "$1.png" >"$1.ref.log" 2>&1
    rm -rf "$HOME"
}
export -f one
rm -f ./*.ref.svg ./*.ref.log
xargs -P "${2:-8}" -L1 bash -c 'one "$0" "$1"' < cases.txt
echo "$(ls ./*.ref.svg | wc -l) of $(wc -l < cases.txt) cases traced"
