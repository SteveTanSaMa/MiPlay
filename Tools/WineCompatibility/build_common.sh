# Shared setup for the pinned Wine patch build recipes.

winecompat_tools="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
project_dir="$(cd "$winecompat_tools/../.." && pwd)"

winecompat_prepare() {
    local family="$1" runtime_argument="$2" archive_argument="$3" legacy_output="$4"
    shift 4
    local requested_tag="${MIPLAY_WINE_RUNTIME_TAG:-}"
    local runtime_override="${runtime_argument:-${MIPLAY_WINE_RUNTIME:-}}"
    local output_override="${MIPLAY_WINE_BUILD_OUTPUT:-$legacy_output}"
    local prepare_options=(--family "$family")
    if [[ -n "$runtime_override" ]]; then prepare_options+=(--runtime "$runtime_override"); fi
    if [[ -n "$output_override" ]]; then prepare_options+=(--output "$output_override"); fi
    if [[ -n "${winecompat_input_stock_override:-}" ]]; then
        prepare_options+=(--input-stock "$winecompat_input_stock_override")
    fi

    work_dir="$(mktemp -d "${TMPDIR:-/tmp}/miplay-wine-patch.XXXXXX")"
    trap 'rm -rf -- "$work_dir"' EXIT
    python3 "$winecompat_tools/build.py" prepare "${prepare_options[@]}" \
        "$requested_tag" "$@" > "$work_dir/metadata"
    {
        IFS= read -r runtime
        IFS= read -r output
        IFS= read -r source_url
        IFS= read -r source_sha256
        IFS= read -r source_root
        IFS= read -r input_stock
        IFS= read -r runtime_tag
    } < "$work_dir/metadata"
    stock_unix="$runtime/lib/wine/x86_64-unix"
    stock_windows="$runtime/lib/wine/x86_64-windows"

    archive="${archive_argument:-${MIPLAY_WINE_SOURCE:-}}"
    if [[ -z "$archive" ]]; then
        archive="$work_dir/source.tar.gz"
        curl --fail --location --retry 2 "$source_url" -o "$archive"
    fi
    printf '%s  %s\n' "$source_sha256" "$archive" | shasum -a 256 -c -
    source_dir="$work_dir/$source_root"
}

winecompat_extract() {
    if (( $# == 0 )); then
        tar -xzf "$archive" -C "$work_dir"
    else
        local part parts=()
        for part in "$@"; do parts+=("$source_root/$part"); done
        tar -xzf "$archive" -C "$work_dir" "${parts[@]}"
    fi
}

winecompat_configure() {
    local target="$1"
    shift
    local bison_prefix
    if command -v brew >/dev/null && bison_prefix="$(brew --prefix bison)"; then
        export PATH="$bison_prefix/bin:$PATH"
    fi
    export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
    export MACOSX_DEPLOYMENT_TARGET="$target"
    mkdir "$work_dir/build"
    cd "$work_dir/build"
    CC="/usr/bin/clang -arch x86_64 -isysroot $SDKROOT -mmacosx-version-min=$target" \
    CXX="/usr/bin/clang++ -arch x86_64 -isysroot $SDKROOT -mmacosx-version-min=$target" \
    LDFLAGS="-isysroot $SDKROOT -mmacosx-version-min=$target" ac_cv_func_pipe2=no \
        "$source_dir/configure" --host=x86_64-apple-darwin --enable-archs=i386,x86_64 \
            --without-freetype --without-x --without-gstreamer --without-vulkan \
            --without-opengl --without-cups --without-dbus --without-fontconfig --without-gnutls \
            --without-krb5 --without-gssapi --without-opencl --without-pcap --without-usb \
            --without-v4l2 --without-sane --without-capi --without-gphoto --without-netapi \
            --without-pulse --without-alsa --without-oss --without-udev --without-unwind \
            --without-ffmpeg --without-inotify "$@"
}

winecompat_make() {
    make -j "${MIPLAY_BUILD_JOBS:-$(sysctl -n hw.ncpu)}" "$@"
}

winecompat_sign_macho() {
    codesign --force --sign - "$1"
    codesign --verify --strict "$1"
}

winecompat_verify_macho_exports() {
    diff -u <(nm -gUj "$1" | sort) <(nm -gUj "$2" | sort)
}

winecompat_verify_macho_imports() {
    diff -u <(otool -L "$1" | awk 'NR > 1 {print $1}' | sort) \
        <(otool -L "$2" | awk 'NR > 1 {print $1}' | sort)
}

winecompat_audio_follow_patch() {
    printf '%s\n' "$winecompat_tools/../WineAudio/wineforge-follow-default-output.patch"
}
