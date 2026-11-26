#!/usr/bin/env bash
set -euo pipefail

tool_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$tool_dir/../WineCompatibility/build_common.sh"

if (( $# > 2 )); then
    echo "usage: $0 [wine-runtime-directory] [wine-source.tar.gz]" >&2
    exit 2
fi
winecompat_prepare wineforge "${1:-}" "${2:-}" "" windowLoader
winecompat_extract loader/main.c loader/main.h loader/wine_info.plist.in COPYING.LIB VERSION
git -C "$source_dir" apply "$tool_dir/wineforge-dock-loader.patch"
# The stock loader uses the no-preloader configuration on x86_64.
touch "$source_dir/config.h"
package_version="$(awk '$1 == "Wine" && $2 == "version" {print $3; exit}' "$source_dir/VERSION")"
if [[ ! "$package_version" =~ ^[0-9]+(\.[0-9]+)+(-[[:alnum:].-]+)?$ ]]; then
    echo "Unrecognized Wine VERSION in the verified source: $runtime_tag" >&2
    exit 1
fi
sed "s/@PACKAGE_VERSION@/$package_version/g" "$source_dir/loader/wine_info.plist.in" > "$work_dir/wine_info.plist"

sdk="$(xcrun --sdk macosx --show-sdk-path)"
loader="$work_dir/wine"
# Mirror WineForge's configure.ac loader flags so Rosetta preserves Wine's
# reserved low address space before ntdll.so initializes.
xcrun clang -arch x86_64 -isysroot "$sdk" -mmacosx-version-min=10.14 \
    -O2 -fvisibility=hidden -I "$source_dir" "$source_dir/loader/main.c" \
    -Wl,-segalign,0x1000,-pagezero_size,0x1000,-sectcreate,__TEXT,__info_plist,"$work_dir/wine_info.plist" \
    -Wl,-no_pie,-image_base,0x200000000,-no_huge,-no_fixup_chains,-segaddr,WINE_RESERVE,0x1000 \
    -o "$loader"
strip -x -S "$loader"
winecompat_sign_macho "$loader"
winecompat_verify_macho_exports "$stock_unix/wine" "$loader"
winecompat_verify_macho_imports "$stock_unix/wine" "$loader"

mkdir -p "$output"
install -m 755 "$loader" "$output/wine"
install -m 644 "$source_dir/COPYING.LIB" "$output/COPYING.LIB"
