#!/usr/bin/env bash
set -euo pipefail

tool_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
project_dir="$(cd "$tool_dir/../.." && pwd)"
revision=686ba8b9978048a22087c77ade6a803b9a9515ce
archive_sha256=59afb4761ee9da69078f9aadca00607d288c5444d5c55e4e6a0c9421f60bfe0e
output="$project_dir/RuntimeAssets/wine-audio/wine-crossover-11.0-1-signed"
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/miplay-wine-audio.XXXXXX")"
trap 'rm -rf -- "$work_dir"' EXIT

if (( $# > 1 )); then
    echo "usage: $0 [wine-source.tar.gz]" >&2
    exit 2
fi
archive="${1:-$work_dir/wine-source.tar.gz}"
if (( $# == 0 )); then
    curl --fail --location --retry 2 \
        "https://codeload.github.com/RRichardsDev/winecx/tar.gz/$revision" -o "$archive"
fi
printf '%s  %s\n' "$archive_sha256" "$archive" | shasum -a 256 -c -

source_dir="$work_dir/winecx-$revision"
tar -xzf "$archive" -C "$work_dir"
patch -d "$source_dir" -p1 -F 0 < "$tool_dir/follow-default-output.patch"

if command -v brew >/dev/null && bison_prefix="$(brew --prefix bison)"; then
    export PATH="$bison_prefix/bin:$PATH"
fi
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export MACOSX_DEPLOYMENT_TARGET=14.0
mkdir "$work_dir/build"
cd "$work_dir/build"
CC="/usr/bin/clang -arch x86_64 -isysroot $SDKROOT" \
CXX="/usr/bin/clang++ -arch x86_64 -isysroot $SDKROOT" \
LDFLAGS="-isysroot $SDKROOT" ac_cv_func_pipe2=no \
    "$source_dir/configure" --host=x86_64-apple-darwin --enable-archs=i386,x86_64 \
        --with-coreaudio --without-freetype --without-x --without-gstreamer --without-vulkan \
        --without-opengl --without-cups --without-dbus --without-fontconfig --without-gnutls \
        --without-krb5 --without-gssapi --without-opencl --without-pcap --without-usb \
        --without-v4l2 --without-sane --without-capi --without-gphoto --without-netapi \
        --without-pulse --without-alsa --without-oss --without-udev --without-unwind \
        --without-ffmpeg --without-inotify
make -j "$(sysctl -n hw.ncpu)" dlls/winecoreaudio.drv/winecoreaudio.so

driver=dlls/winecoreaudio.drv/winecoreaudio.so
strip -x -S "$driver"
install_name_tool -add_rpath @loader_path/../.. "$driver"
codesign --force --sign - "$driver"
codesign --verify --strict "$driver"
mkdir -p "$output"
install -m 755 "$driver" "$output/winecoreaudio.so"
install -m 644 "$source_dir/COPYING.LIB" "$output/COPYING.LIB"
