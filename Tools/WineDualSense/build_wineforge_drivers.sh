#!/usr/bin/env bash
set -euo pipefail

tool_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$tool_dir/../WineCompatibility/build_common.sh"

if (( $# > 2 )); then
    echo "usage: $0 [wine-runtime-directory] [wine-source.tar.gz]" >&2
    exit 2
fi
winecompat_prepare wineforge "${1:-}" "${2:-}" "${MIPLAY_DUALSENSE_BUILD_OUTPUT:-}" hapticsUnixBus hapticsAudio hapticsWindowsBus hapticsMMDevice input
python3 "$tool_dir/verify_dinput_abi.py" --runtime-tag "$runtime_tag" --stock "$input_stock"
winecompat_extract
install -m 644 "$tool_dir/dualsense_bt.h" "$source_dir/dlls/winecoreaudio.drv/dualsense_bt.h"
git -C "$source_dir" apply "$(winecompat_audio_follow_patch)"
# The bridge transport and DInput report conversion are unchanged across the two builds.
git -C "$source_dir" apply "$tool_dir/native-dualsense-dinput-reports.patch"
git -C "$source_dir" apply "$tool_dir/wineforge-native-dualsense.patch"
git -C "$source_dir" apply "$tool_dir/native-dualsense-endpoint-lookup.patch"
git -C "$source_dir" apply "$tool_dir/native-dualsense-control-retry.patch"
git -C "$source_dir" apply "$tool_dir/native-dualsense-endpoint-count.patch"
git -C "$source_dir" apply "$tool_dir/native-dualsense-pad-reconnect.patch"
git -C "$source_dir" apply "$tool_dir/native-dualsense-pcm-handshake.patch"
python3 "$tool_dir/test_control.py" --source-root "$source_dir"
python3 "$tool_dir/test_reconnect.py" --source-root "$source_dir"
python3 "$tool_dir/test_endpoint_enumeration.py"
clang -fsanitize=address,undefined "$tool_dir/test_standby.c" -framework CoreAudio \
    -framework AudioToolbox -framework CoreFoundation -o "$work_dir/test_standby"
"$work_dir/test_standby"
python3 "$tool_dir/test_dinput.py" --source-root "$source_dir"

sdl_include="${MIPLAY_SDL2_INCLUDE:-/opt/homebrew/opt/sdl2/include/SDL2}"
if [[ ! -f "$sdl_include/SDL.h" ]]; then
    echo "Set MIPLAY_SDL2_INCLUDE to the directory containing SDL 2's SDL.h" >&2
    exit 1
fi

SDL2_CFLAGS="-I$sdl_include -D_THREAD_SAFE" ac_cv_lib_soname_SDL2=libSDL2-2.0.0.dylib \
    winecompat_configure 14.0 --with-coreaudio --with-sdl
grep -qx '#define SONAME_LIBSDL2 "libSDL2-2.0.0.dylib"' include/config.h
MIPLAY_BUILD_JOBS="${MIPLAY_BUILD_JOBS:-4}" winecompat_make dlls/winebus.sys/winebus.so dlls/winebus.sys/x86_64-windows/winebus.sys \
    dlls/winecoreaudio.drv/winecoreaudio.so dlls/mmdevapi/x86_64-windows/mmdevapi.dll dlls/dinput8/x86_64-windows/dinput8.dll

pe_abi() {
    x86_64-w64-mingw32-objdump -p "$1" | awk '
        /file format/ {print $NF}
        /DLL Name:/ {print $NF}
        /\[Ordinal\/Name Pointer\] Table/ {exports=1; next}
        exports && /^[[:space:]]*\[/ {print $(NF-2), $NF}
        exports && /^$/ {exports=0}
    ' | sort
}

mkdir "$work_dir/modules"
for module in dlls/winebus.sys/winebus.so dlls/winecoreaudio.drv/winecoreaudio.so; do
    name="${module##*/}"
    strip -x -S "$module"
    install_name_tool -add_rpath @loader_path/../.. "$module"
    winecompat_sign_macho "$module"
    winecompat_verify_macho_exports "$stock_unix/$name" "$module"
    winecompat_verify_macho_imports "$stock_unix/$name" "$module"
    install -m 755 "$module" "$work_dir/modules/$name"
done
for module in dlls/winebus.sys/x86_64-windows/winebus.sys dlls/mmdevapi/x86_64-windows/mmdevapi.dll \
              dlls/dinput8/x86_64-windows/dinput8.dll; do
    name="${module##*/}"
    x86_64-w64-mingw32-strip --strip-debug "$module"
    diff -u <(pe_abi "$stock_windows/$name") <(pe_abi "$module")
    install -m 644 "$module" "$work_dir/modules/$name"
done
python3 "$tool_dir/verify_dinput_abi.py" --runtime-tag "$runtime_tag" \
    --stock "$stock_windows/dinput8.dll" --candidate "$work_dir/modules/dinput8.dll"

mkdir -p "$output"
install -m 755 "$work_dir/modules/"*.so "$output/"
install -m 644 "$work_dir/modules/"*.dll "$work_dir/modules/winebus.sys" "$source_dir/COPYING.LIB" "$output/"
