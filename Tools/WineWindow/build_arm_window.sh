#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
out=../../RuntimeAssets/wine-window/arm64
mkdir -p "$out"
# Only the re-export install name is needed. The paired Wine driver stays local.
echo 'int placeholder;' | xcrun clang -arch arm64 -dynamiclib -x c - \
  -install_name @loader_path/miplay-original.so -o "$dir/import.dylib"
xcrun clang -arch arm64 -dynamiclib -O2 -fblocks -Wall -Werror -framework AppKit \
  -framework QuartzCore -framework Metal -Wl,-reexport_library,"$dir/import.dylib" \
  -install_name @rpath/winemac.so arm_window.m -o "$out/winemac.so"
codesign --force --sign - "$out/winemac.so"
codesign --verify --strict "$out/winemac.so"
python3 ../WineCompatibility/arm_modules.py --record window
