#!/bin/bash
# Isolated Wine build. Does not run the resulting loader or access a prefix.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
archive=${1:?Pass wine-source-crossover-preview-20261211.tar.xz}
toolchain=$(cd "${2:?Pass llvm-mingw-20261020-ucrt-macos-universal}" && pwd)
stock=$(cd "${3:?Pass the CrossOver Preview runtime}/lib/wine" && pwd)
project=$(cd "$here/../../.." && pwd)
[[ $(uname -m) == arm64 ]] || exit 2
expected=19d0b30d10adb560dc51ef66a08d79e9dc932ea11a7e7e4824fbb3e744404b8b
check_archive() {
[[ $(shasum -a 256 < "$1" | cut -d' ' -f1) == "$expected" ]] || { echo "Unexpected Wine archive" >&2; exit 1; }
}
for arch in arm64ec aarch64 i686 x86_64; do
    test -x "$toolchain/bin/$arch-w64-mingw32-clang"
done
work=$(mktemp -d /tmp/miplay-cx-build.XXXXXX)
echo "Build directory $work"
trap 'if [[ $? == 0 ]]; then /usr/bin/trash "$work"; else echo "Build diagnostics retained in $work" >&2; fi' EXIT
mkdir "$work"/{shims,src,out,modules}
cp "$archive" "$work/src.tar.xz"
check_archive "$work/src.tar.xz"
tar -xf "$work/src.tar.xz" --strip-components 1 -C "$work/src"
python3 -B "$here/check_patches.py" "$work/src" --stock
git -C "$work/src" apply --no-index "$here/miplay-arm64.patch"
python3 -B "$here/check_patches.py" "$work/src"
git -C "$work/src" apply --no-index "$here/native-dualsense.patch"
python3 -B "$here/check_iohid.py" "$work/src"
cp "$here/../../WineDualSense/dualsense_bt.h" "$work/src/dlls/winecoreaudio.drv/"
ln -s "$toolchain" "$work/llvm"
for exe in "$work"/llvm/bin/*-w64-mingw32-*; do ln -s "$exe" "$work/shims/"; done
export PATH="$work/shims:/opt/homebrew/opt/bison/bin:/opt/homebrew/bin:/usr/bin:/bin:$work/llvm/bin"
export SDKROOT="$(xcrun --show-sdk-path)" MACOSX_DEPLOYMENT_TARGET=27.0
export CC="/usr/bin/clang -arch arm64" CFLAGS="-O2" CODESIGN_IDENTITY=-
unset PROVISIONING_PROFILE DESTDIR MAKEFLAGS
(
    cd "$work/out"
    ../src/configure --prefix="$work/stage" --enable-archs=arm64ec,aarch64,i386 --with-mingw=llvm-mingw \
        --disable-tests --without-x --without-wayland --with-coreaudio --with-freetype --with-sdl
    nice -n 15 make -j2 dlls/winebus.sys/winebus.so dlls/winecoreaudio.drv/winecoreaudio.so \
        dlls/winebus.sys/aarch64-windows/winebus.sys dlls/mmdevapi/aarch64-windows/mmdevapi.dll \
        dlls/dinput8/aarch64-windows/dinput8.dll
) >"$work/build.log" 2>&1
cd "$work/out"
unix=(dlls/winebus.sys/winebus.so dlls/winecoreaudio.drv/winecoreaudio.so)
windows=(dlls/winebus.sys/aarch64-windows/winebus.sys dlls/mmdevapi/aarch64-windows/mmdevapi.dll
         dlls/dinput8/aarch64-windows/dinput8.dll)
for file in "${unix[@]}"; do
    name=${file##*/}
    target="$work/modules/$name"
    cp "$file" "$target"
    strip -x -S "$target"
    codesign --force -s - "$target"
    diff <(nm -gU "$stock/aarch64-unix/$name" | awk '{print $3}' | sort) <(nm -gU "$target" | awk '{print $3}' | sort)
done
exports() { "$work/llvm/bin/llvm-readobj" --coff-exports "$1" | grep -E 'Ordinal:|Name:'; }
for file in "${windows[@]}"; do
    name=${file##*/}
    "$work/llvm/bin/llvm-strip" --strip-debug "$file" -o "$work/modules/$name"
    diff <(exports "$stock/aarch64-windows/$name") <(exports "$work/modules/$name")
done
pad="$project/RuntimeAssets/wine-dualsense/cxpreview-1123-arm64"
mkdir -p "$pad"
cp "$work/modules"/{winebus.so,winecoreaudio.so,winebus.sys,mmdevapi.dll,dinput8.dll} "$work/src/COPYING.LIB" "$pad/"
python3 "$project/Tools/WineCompatibility/arm_modules.py" --record cxpreview
