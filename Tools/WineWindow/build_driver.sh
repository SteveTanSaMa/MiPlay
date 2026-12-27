#!/usr/bin/env bash
set -euo pipefail

tool_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$tool_dir/../WineCompatibility/build_common.sh"

if (( $# > 2 )); then
    echo "usage: $0 [wine-runtime-directory] [wine-source.tar.gz]" >&2
    exit 2
fi
winecompat_prepare crossover "${1:-}" "${2:-}" "" --require lib/wine/x86_64-unix/ntdll.so --require lib/wine/x86_64-unix/win32u.so windowDriver windowLoader
winecompat_extract
for driver_patch in macos27-mission-control.patch game-presentation.patch macos-ime-activation.patch \
                    macos-ime-placement.patch macos-ime-commit.patch game-window-loader.patch \
                    first-presented-frame.patch memory-diagnostics.patch focus-reconcile.patch; do
    git -C "$source_dir" apply "$tool_dir/$driver_patch"
done
install -m 644 "$tool_dir/miplay_memory.h" "$source_dir/dlls/winemac.drv/miplay_memory.h"

winecompat_configure 14.0

# Link against the modules that will be loaded by the pinned runtime.
ln -s "$stock_unix/ntdll.so" dlls/ntdll/ntdll.so
ln -s "$stock_unix/win32u.so" dlls/win32u/win32u.so
driver_ldflags="-isysroot $SDKROOT -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET"
driver_ldflags="$driver_ldflags -Wl,-rpath,@loader_path/../.."
driver_ldflags="$driver_ldflags -Wl,-rpath,@loader_path/../../GStreamer.framework/Versions/1.0/lib"
driver_ldflags="$driver_ldflags -Wl,-rpath,@loader_path/../../GStreamer.framework/Libraries"
winecompat_make -o dlls/ntdll/ntdll.so -o dlls/win32u/win32u.so \
    "LDFLAGS=$driver_ldflags" dlls/winemac.drv/winemac.so

driver=dlls/winemac.drv/winemac.so
strip -x -S "$driver"
winecompat_sign_macho "$driver"
winecompat_verify_macho_exports "$stock_unix/winemac.so" "$driver"
winecompat_verify_macho_imports "$stock_unix/winemac.so" "$driver"

winecompat_make loader/wine
loader=loader/wine
strip -x -S "$loader"
winecompat_sign_macho "$loader"
winecompat_verify_macho_exports "$stock_unix/wine" "$loader"

mkdir -p "$output"
install -m 755 "$driver" "$output/winemac.so"
install -m 755 "$loader" "$output/wine"
install -m 644 "$source_dir/COPYING.LIB" "$output/COPYING.LIB"
