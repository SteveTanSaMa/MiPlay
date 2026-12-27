#!/bin/bash
# Build just the six Wine components. No game, prefix, or installed runtime is touched.
set -euo pipefail
tools=$(cd "$(dirname "$0")" && pwd)
project=$(cd "$tools/../.." && pwd)
source_tree=${1:?Pass the MetalSharp-Wine source/wine repository}
toolchain=$(cd "${2:?Pass llvm-mingw-20261020-ucrt-macos-universal}" && pwd)
stock=$(cd "${3:?Pass the MetalSharp Wine 16 ARM runtime root}/lib/wine" && pwd)
revision=00e93fb8c0536e968f4edb462bc8892fcf0d4d9e
work=$(mktemp -d /tmp/miplay-ms16.XXXXXX)
trap 'rm -rf "$work"' EXIT
mkdir "$work"/{src,shims,out,modules}
git -C "$source_tree" archive "$revision" | tar -xf - -C "$work/src"
git -C "$work/src" apply "$tools/metalsharp-16-native-dualsense.patch" "$tools/../WineWindow/metalsharp-zf-browser.patch"
cp "$tools/dualsense_bt.h" "$work/src/dlls/winecoreaudio.drv/"
ln -s "$toolchain" "$work/llvm"
for exe in "$work"/llvm/bin/*-w64-mingw32-*; do ln -s "$exe" "$work/shims/"; done
export PATH="$work/shims:/opt/homebrew/opt/bison/bin:/opt/homebrew/bin:/usr/bin:/bin:$work/llvm/bin"
export SDKROOT="$(xcrun --show-sdk-path)" MACOSX_DEPLOYMENT_TARGET=15.0
cd "$work/out"
SDL2_CFLAGS="-I/opt/homebrew/opt/sdl2/include/SDL2 -D_THREAD_SAFE" ac_cv_lib_soname_SDL2=libSDL2-2.0.0.dylib \
 LDFLAGS="-Wl,-headerpad_max_install_names" CC="/usr/bin/clang -arch arm64" CFLAGS="-O2" \
 ../src/configure --enable-archs=arm64ec,aarch64,i386 --with-mingw=llvm-mingw --disable-tests --with-coreaudio --with-sdl \
 --without-x --without-wayland --without-gstreamer --without-vulkan --without-opengl --without-cups --without-gnutls \
 --without-freetype --without-fontconfig --without-ffmpeg --without-opencl --without-usb
unix=(dlls/winebus.sys/winebus.so dlls/winecoreaudio.drv/winecoreaudio.so)
windows=(dlls/winebus.sys/aarch64-windows/winebus.sys dlls/mmdevapi/aarch64-windows/mmdevapi.dll
         dlls/dinput8/aarch64-windows/dinput8.dll dlls/kernelbase/aarch64-windows/kernelbase.dll)
make -j6 "${unix[@]}" "${windows[@]}"
for file in "${unix[@]}"; do
    name=${file##*/}
    target="$work/modules/$name"
    cp "$file" "$target"
    strip -x -S "$target"
    install_name_tool -add_rpath @loader_path/../.. "$target"
    codesign --force -s - "$target"
    diff <(nm -gU "$stock/aarch64-unix/$name" | awk '{print $3}' | sort) <(nm -gU "$target" | awk '{print $3}' | sort)
done
exports() { "$work/llvm/bin/llvm-readobj" --coff-exports "$1" | grep -E 'Ordinal:|Name:'; }
for file in "${windows[@]}"; do
    name=${file##*/}
    "$work/llvm/bin/llvm-strip" --strip-debug "$file" -o "$work/modules/$name"
    diff <(exports "$stock/aarch64-windows/$name") <(exports "$work/modules/$name")
done
pad="$project/RuntimeAssets/wine-dualsense/metalsharp-16-arm64"
browser="$project/RuntimeAssets/wine-window/metalsharp-16-arm64"
mkdir -p "$pad" "$browser"
cp "$work/modules"/{winebus.so,winecoreaudio.so,winebus.sys,mmdevapi.dll,dinput8.dll} "$work/src/COPYING.LIB" "$pad/"
cp "$work/modules/kernelbase.dll" "$browser/"
python3 "$tools/../WineCompatibility/arm_modules.py" --record metalsharp
