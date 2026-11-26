#!/usr/bin/env bash
# Builds one Windows PE module. Never installs into a Wine environment or prefix.
set -euo pipefail

tool_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$tool_dir/../WineCompatibility/build_common.sh"

if (( $# > 1 )); then
    echo "usage: $0 [wine-source.tar.gz]" >&2
    exit 2
fi
winecompat_input_stock_override="${MIPLAY_DINPUT_STOCK_DLL:-}"
winecompat_prepare crossover "" "${1:-}" "${MIPLAY_DINPUT_BUILD_OUTPUT:-}" input
stock="$input_stock"
python3 "$tool_dir/verify_dinput_abi.py" --runtime-tag "$runtime_tag" --stock "$stock"
winecompat_extract
for patch_file in "$tool_dir/native-dualsense-dinput.patch" "$tool_dir/native-dualsense-dinput-reports.patch"; do
    patch -d "$source_dir" -p1 -F 0 < "$patch_file"
done
python3 "$tool_dir/test_dinput.py" --source-root "$source_dir"

winecompat_configure 14.0 --without-coreaudio --without-sdl
winecompat_make dlls/dinput8/x86_64-windows/dinput8.dll
candidate="$work_dir/build/dlls/dinput8/x86_64-windows/dinput8.dll"
x86_64-w64-mingw32-strip --strip-debug "$candidate"
python3 "$tool_dir/verify_dinput_abi.py" --runtime-tag "$runtime_tag" --stock "$stock" --candidate "$candidate"
mkdir -p "$output"
install -m 644 "$candidate" "$output/.dinput8.dll.tmp"
mv -f "$output/.dinput8.dll.tmp" "$output/dinput8.dll"
shasum -a 256 "$output/dinput8.dll"
