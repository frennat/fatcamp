#!/bin/sh
# Render movement GIF replays.
#   tools/gifrig/render.sh bench backsquat        -> tools/gifrig/out/<key>.gif
#   tools/gifrig/render.sh --all                  -> every motions/*.json
#   tools/gifrig/render.sh --preview bench        -> 3 PNG frames only (out/_frames_<key>/)
#   extra flags: --out DIR  --keep-frames  --save-blend FILE.blend  --res N  --frames N  --view YAW,PITCH
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
BLENDER="${BLENDER:-/Applications/Blender.app/Contents/MacOS/Blender}"
if [ ! -x "$HERE/bin/giftool" ] || [ "$HERE/giftool.swift" -nt "$HERE/bin/giftool" ]; then
  mkdir -p "$HERE/bin"
  swiftc -O "$HERE/giftool.swift" -o "$HERE/bin/giftool"
fi
"$BLENDER" -b --factory-startup -P "$HERE/gifrig.py" -- "$@" 2>&1 | grep -E '^\[gifrig\] (RESULT|SUMMARY)|Error|Traceback' || true
