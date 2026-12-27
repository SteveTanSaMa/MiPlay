#!/bin/bash
# Isolated Wine build. Does not run the resulting loader or access a prefix.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
archive=${1:?Pass wine-source-crossover-preview-20261211.tar.xz}
toolchain=$(cd "${2:?Pass llvm-mingw-20261020-ucrt-macos-universal}" && pwd)
output=${3:?Pass a new build output directory}
[[ $(uname -m) == arm64 && ! -e "$output" && ! -L "$output" ]] || exit 2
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
mkdir "$work"/{shims,src,out}
cp "$archive" "$work/src.tar.xz"
check_archive "$work/src.tar.xz"
tar -xf "$work/src.tar.xz" --strip-components 1 -C "$work/src"
python3 -B "$here/check_patches.py" "$work/src" --stock
git -C "$work/src" apply --no-index "$here/miplay-arm64.patch"
python3 -B "$here/check_patches.py" "$work/src"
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
    # The linker consumes the embedded plist but the generated rule omits that prerequisite.
    make loader/wine.app/Contents/Info.plist loader/wine.app/Contents/PkgInfo loader/wine.inf
    make -j2 loader/wine.app/Contents/MacOS/wine server/wineserver dlls/ntdll/ntdll.so \
        dlls/win32u/win32u.so dlls/ntdll/aarch64-windows/ntdll.dll
    make -j2 install-lib
) >"$work/build.log" 2>&1
python3 -B "$here/assemble.py" "$work" "$output"
