#!/usr/bin/env bash
set -euo pipefail

tool_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$tool_dir/../WineCompatibility/build_common.sh"

if (( $# > 2 )); then
    echo "usage: $0 [wine-runtime-directory] [wine-source.tar.gz]" >&2
    exit 2
fi
winecompat_prepare wineforge "${1:-}" "${2:-}" "${MIPLAY_PASSWORD_MASK_BUILD_OUTPUT:-}" passwordFallback
stock_pe="$stock_windows/dwrite.dll"
winecompat_extract
git -C "$source_dir" apply "$tool_dir/wineforge-password-mask-fallback.patch"

winecompat_configure 14.0 --without-coreaudio --without-sdl

module=dlls/dwrite/x86_64-windows/dwrite.dll
MIPLAY_BUILD_JOBS="${MIPLAY_BUILD_JOBS:-4}" winecompat_make "$module"
x86_64-w64-mingw32-strip --strip-debug "$module"
python3 - "$project_dir/Tools/WineDualSense/verify_dinput_abi.py" "$stock_pe" "$module" "$runtime_tag" <<'PYTHON'
import runpy
import sys

PE = runpy.run_path(sys.argv[1])["PE"]
stock, candidate = map(PE, sys.argv[2:4])
if candidate.exports != stock.exports:
    raise SystemExit(f"Candidate DirectWrite exports differ from stock: {candidate.exports} vs {stock.exports}")
added = candidate.imports - stock.imports
removed = stock.imports - candidate.imports
# Wine 12: MinGW resolves these five KernelBase imports through Kernel32.
# Require matching removals and verify the pinned runtime exports every symbol.
if sys.argv[4] == "wineforge-12.0-rc2-0.6.11":
    import subprocess
    from pathlib import Path
    kernel = Path(sys.argv[2]).with_name("kernel32.dll")
    table = subprocess.check_output(["x86_64-w64-mingw32-objdump", "-p", kernel], text=True)
    exports = {line.split()[-1] for line in table.splitlines() if "+base[" in line}
    for name in {"GetModuleHandleW", "GetProcAddress", "GetTickCount", "HeapAlloc", "HeapReAlloc"} & exports:
        if ("kernel32.dll", name) in added and ("kernelbase.dll", name) in removed:
            added.remove(("kernel32.dll", name))
            removed.remove(("kernelbase.dll", name))
# Some MinGW builds inline the last strcpy call in the module.
if added or removed - {("ucrtbase.dll", "strcpy")}:
    print("Added imports:", sorted(added))
    print("Removed imports:", sorted(removed))
    raise SystemExit("Candidate DirectWrite imports differ from stock")
print(f"Verified DirectWrite ABI: {len(stock.exports)} exports, no unexpected imports, {len(removed)} omitted imports")
PYTHON

mkdir -p "$output"
install -m 644 "$module" "$source_dir/COPYING.LIB" "$output/"
shasum -a 256 "$output/dwrite.dll"
