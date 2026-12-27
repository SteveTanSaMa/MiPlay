#!/bin/bash
set -euo pipefail

tool_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$tool_dir/../WineCompatibility/build_common.sh"

if (( $# > 2 )); then
    echo "usage: $0 [wine-runtime-directory] [wine-source.tar.gz]" >&2
    exit 2
fi

winecompat_prepare wineforge "${1:-}" "${2:-}" "" crypt32 wintrust
winecompat_extract
git -C "$source_dir" apply "$tool_dir/wineforge-ngx-signer.patch"
winecompat_configure 14.0 --without-coreaudio --without-sdl
winecompat_make dlls/crypt32/x86_64-windows/crypt32.dll dlls/wintrust/x86_64-windows/wintrust.dll

x86_64-w64-mingw32-strip --strip-debug \
    dlls/crypt32/x86_64-windows/crypt32.dll dlls/wintrust/x86_64-windows/wintrust.dll
mkdir -p "$output"
install -m 755 dlls/crypt32/x86_64-windows/crypt32.dll "$output/crypt32.dll"
install -m 755 dlls/wintrust/x86_64-windows/wintrust.dll "$output/wintrust.dll"
install -m 644 "$source_dir/COPYING.LIB" "$output/COPYING.LIB"
printf 'built %s\n' "$output"