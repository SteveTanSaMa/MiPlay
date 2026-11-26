#!/usr/bin/env bash
set -euo pipefail

tool_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$tool_dir/../WineCompatibility/build_common.sh"

if (( $# > 2 )); then
    echo "usage: $0 [wine-runtime-directory] [wine-source.tar.gz]" >&2
    exit 2
fi
winecompat_prepare wineforge "${1:-}" "${2:-}" "" audio
stock="$stock_unix/winecoreaudio.so"
winecompat_extract
git -C "$source_dir" apply "$tool_dir/wineforge-follow-default-output.patch"

winecompat_configure 14.0 --with-coreaudio --without-sdl
winecompat_make dlls/winecoreaudio.drv/winecoreaudio.so

driver=dlls/winecoreaudio.drv/winecoreaudio.so
strip -x -S "$driver"
winecompat_sign_macho "$driver"
winecompat_verify_macho_exports "$stock" "$driver"
winecompat_verify_macho_imports "$stock" "$driver"

mkdir -p "$output"
install -m 755 "$driver" "$output/winecoreaudio.so"
install -m 644 "$source_dir/COPYING.LIB" "$output/COPYING.LIB"
