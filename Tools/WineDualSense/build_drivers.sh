#!/usr/bin/env bash
set -euo pipefail

tool_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$tool_dir/../WineCompatibility/build_common.sh"

if (( $# > 1 )); then
    echo "usage: $0 [wine-source.tar.gz]" >&2
    exit 2
fi
winecompat_prepare crossover "" "${1:-}" "${MIPLAY_DUALSENSE_BUILD_OUTPUT:-}" \
    --allow-missing-default-runtime hapticsUnixBus hapticsAudio hapticsWindowsBus hapticsMMDevice input
winecompat_extract
install -m 644 "$tool_dir/dualsense_bt.h" "$source_dir/dlls/winecoreaudio.drv/dualsense_bt.h"
for patch_file in "$project_dir/Tools/WineAudio/follow-default-output.patch" \
                  "$tool_dir/native-dualsense-hid.patch" "$tool_dir/native-dualsense-audio.patch" \
                  "$tool_dir/native-dualsense-hotplug.patch" "$tool_dir/native-dualsense-dinput.patch" \
                  "$tool_dir/native-dualsense-dinput-reports.patch"; do
    patch -d "$source_dir" -p1 -F 0 < "$patch_file"
done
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

sdl_include="${MIPLAY_SDL2_INCLUDE:-/opt/homebrew/opt/sdl2/include/SDL2}"
if [[ ! -f "$sdl_include/SDL.h" ]]; then
    echo "Set MIPLAY_SDL2_INCLUDE to the directory containing SDL 2's SDL.h" >&2
    exit 1
fi

SDL2_CFLAGS="-I$sdl_include -D_THREAD_SAFE" ac_cv_lib_soname_SDL2=libSDL2-2.0.0.dylib \
    winecompat_configure 14.0 --with-coreaudio --with-sdl
grep -qx '#define SONAME_LIBSDL2 "libSDL2-2.0.0.dylib"' include/config.h
winecompat_make dlls/winebus.sys/all dlls/winecoreaudio.drv/winecoreaudio.so dlls/mmdevapi/all dlls/dinput8/x86_64-windows/dinput8.dll

mkdir "$work_dir/modules"
for path in dlls/winebus.sys/winebus.so dlls/winecoreaudio.drv/winecoreaudio.so; do
    name="${path##*/}"
    strip -x -S "$path"
    install_name_tool -add_rpath @loader_path/../.. "$path"
    winecompat_sign_macho "$path"
    install -m 755 "$path" "$work_dir/modules/$name"
done
for path in dlls/winebus.sys/x86_64-windows/winebus.sys dlls/mmdevapi/x86_64-windows/mmdevapi.dll dlls/dinput8/x86_64-windows/dinput8.dll; do
    x86_64-w64-mingw32-strip --strip-debug "$path"
    install -m 644 "$path" "$work_dir/modules/"
done
mkdir -p "$output"
install -m 755 "$work_dir/modules/"*.so "$output/"
install -m 644 "$work_dir/modules/winebus.sys" "$work_dir/modules/mmdevapi.dll" "$work_dir/modules/dinput8.dll" "$source_dir/COPYING.LIB" "$output/"
