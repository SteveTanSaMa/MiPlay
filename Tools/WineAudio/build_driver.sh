#!/usr/bin/env bash
set -euo pipefail

tool_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$tool_dir/../WineCompatibility/build_common.sh"

if (( $# > 1 )); then
    echo "usage: $0 [wine-source.tar.gz]" >&2
    exit 2
fi
winecompat_prepare crossover "" "${1:-}" "" --allow-missing-default-runtime audio
winecompat_extract
patch -d "$source_dir" -p1 -F 0 < "$tool_dir/follow-default-output.patch"

winecompat_configure 14.0 --with-coreaudio
winecompat_make dlls/winecoreaudio.drv/winecoreaudio.so

driver=dlls/winecoreaudio.drv/winecoreaudio.so
strip -x -S "$driver"
install_name_tool -add_rpath @loader_path/../.. "$driver"
winecompat_sign_macho "$driver"
mkdir -p "$output"
install -m 755 "$driver" "$output/winecoreaudio.so"
install -m 644 "$source_dir/COPYING.LIB" "$output/COPYING.LIB"
