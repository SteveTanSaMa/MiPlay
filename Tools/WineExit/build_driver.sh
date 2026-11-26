#!/usr/bin/env bash
set -euo pipefail

tool_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$tool_dir/../WineCompatibility/build_common.sh"

if (( $# > 2 )); then
    echo "usage: $0 [wine-runtime-directory] [wine-source.tar.gz]" >&2
    exit 2
fi
winecompat_prepare crossover "${1:-}" "${2:-}" "" exit
stock_pe="$stock_windows/ntdll.dll"
winecompat_extract
patch -d "$source_dir" -p1 -F 0 < "$tool_dir/threadpool-shutdown.patch"

winecompat_configure 14.0
winecompat_make dlls/ntdll/x86_64-windows/ntdll.dll
driver=dlls/ntdll/x86_64-windows/ntdll.dll
x86_64-w64-mingw32-strip --strip-debug "$driver"
python3 "$tool_dir/verify_pe_abi.py" --runtime-tag "$runtime_tag" "$stock_pe" "$driver"
mkdir -p "$output"
install -m 644 "$driver" "$output/ntdll.dll"
install -m 644 "$source_dir/COPYING.LIB" "$output/COPYING.LIB"
shasum -a 256 "$output/ntdll.dll"
