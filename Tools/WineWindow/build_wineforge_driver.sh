#!/usr/bin/env bash
set -euo pipefail

tool_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$tool_dir/../WineCompatibility/build_common.sh"

if (( $# > 2 )); then
    echo "usage: $0 [wine-runtime-directory] [wine-source.tar.gz]" >&2
    exit 2
fi
sdk_version="$(xcrun --sdk macosx --show-sdk-version)"
if (( ${sdk_version%%.*} < 27 )); then
    echo "The WineForge driver requires the macOS 27 SDK or newer." >&2
    exit 2
fi

winecompat_prepare wineforge "${1:-}" "${2:-}" "" windowDriver
stock="$stock_unix/winemac.so"
winecompat_extract
git -C "$source_dir" apply "$tool_dir/wineforge-borderless-fullscreen.patch"

winecompat_configure 10.14 --without-sdl

ln -s "$stock_unix/ntdll.so" dlls/ntdll/ntdll.so
ln -s "$stock_unix/win32u.so" dlls/win32u/win32u.so
driver_ldflags="-isysroot $SDKROOT -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET"
while IFS= read -r rpath; do
    driver_ldflags+=" -Wl,-rpath,$rpath"
done < <(otool -l "$stock" | awk '/cmd LC_RPATH/ { seen=1; next } seen && /path / { print $2; seen=0 }')
winecompat_make -o dlls/ntdll/ntdll.so -o dlls/win32u/win32u.so \
    "LDFLAGS=$driver_ldflags" dlls/winemac.drv/winemac.so

driver=dlls/winemac.drv/winemac.so
strip -x -S "$driver"
winecompat_sign_macho "$driver"
winecompat_verify_macho_exports "$stock" "$driver"
winecompat_verify_macho_imports "$stock" "$driver"

mkdir -p "$output"
install -m 755 "$driver" "$output/winemac.so"
install -m 644 "$source_dir/COPYING.LIB" "$output/COPYING.LIB"
