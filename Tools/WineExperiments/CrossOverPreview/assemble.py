#!/usr/bin/env python3
"""Assemble a local development artifact. Never invoke wine or initialize a prefix."""
import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import re
import shutil
import struct
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
GPTK = HERE.parents[2] / "RuntimeAssets/gptk"
SOURCE_SHA = "19d0b30d10adb560dc51ef66a08d79e9dc932ea11a7e7e4824fbb3e744404b8b"
RENDER = ("d3d10", "d3d11", "d3d12", "d3d12core", "dxgi")
TRANSLATOR = "libcrossarchitecture"
LOADER = "lib/wine/aarch64-unix/wine.app"
BUNDLE_ID = "SteveTan.MiPlay.CXWineLoader"


def require(test, message):
    if not test:
        raise ValueError(str(message))


def digest(path):
    result = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1 << 20), b""):
            result.update(block)
    return result.hexdigest()


def check_pe(path, machine):
    require(path.is_file() and not path.is_symlink(), path)
    with path.open("rb") as stream:
        data = stream.read(4096)
    require(data[:2] == b"MZ" and data[64:81] == b"Wine builtin DLL\0", path)
    offset = struct.unpack_from("<I", data, 60)[0]
    require(96 <= offset <= len(data) - 264 and data[offset:offset + 4] == b"PE\0\0"
            and struct.unpack_from("<H", data, offset + 4)[0] == machine
            and data[offset + 24:offset + 26] == b"\x0b\x02", path)


def verify_gptk(seed):
    entries = {}
    for line in (HERE / "gptk.sha256").read_text().splitlines():
        value, name = line.split("  ", 1)
        require(name not in entries and re.fullmatch("[a-f0-9]{64}", value), name)
        entries[name] = value
        path = seed / name
        require(not path.is_symlink() and path.resolve().is_relative_to(seed.resolve())
                and digest(path) == value, f"Unexpected GPTK component: {name}")
    external = seed / "external"
    actual = set()
    for path in external.rglob("*"):
        if path.is_symlink():
            require(path.resolve(strict=True).is_relative_to(external.resolve()), path)
        elif path.is_file() and path.name != ".DS_Store":
            actual.add(str(path.relative_to(seed)))
    require(actual == {k for k in entries if k.startswith("external/")}, "Unlisted GPTK files")


def check_translator(work):
    verify_gptk(GPTK)
    dll = GPTK / "wine/aarch64-windows/libcrossarchitecture.dll"
    # A linked ARM64EC image carries the AMD64 disk header. Verify its
    # hybrid metadata via LLVM as well as the pinned Apple payload.
    check_pe(dll, 0x8664)
    source = (work / "src/dlls/ntdll/signal_arm64ec.c").read_text()
    start = source.index("NTSTATUS arm64ec_process_init(")
    body = source[start:source.index("\n}", start)]
    required = set(re.findall(r"^    GET_PTR\( (\w+) \);", body, re.M))
    required.update(re.findall(r'RtlFindExportedRoutineByName\( module, "(\w+)" \)', body))
    exports = subprocess.check_output([work / "llvm/bin/llvm-readobj", "--coff-exports", dll], text=True)
    require("Format: COFF-ARM64EC" in exports, "Missing ARM64EC metadata")
    missing = required - set(re.findall(r"^  Name: (\w+)$", exports, re.M))
    require(len(required) >= 20 and not missing, f"Translator ABI mismatch: {sorted(missing)}")
    return len(required)


def inspect(root, loader_id=BUNDLE_ID, loader_version="11.23"):
    unix = root / "lib/wine/aarch64-unix"
    windows = root / "lib/wine/aarch64-windows"
    app = root / LOADER
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    require(info["CFBundleIdentifier"] == loader_id and info["CFBundleVersion"] == loader_version, info)
    executable = app / "Contents/MacOS/wine"
    # The upstream wrapper triggers reexec_loader and the 4K-page spawn.
    entry = root / "bin/wine"
    require(entry.is_file() and not entry.is_symlink(), "Missing Wine wrapper")
    for binary, loader in ((entry, False), (executable, True)):
        symbols = subprocess.check_output(["nm", binary], text=True)
        require(("_wine_main_preload_info" in symbols) == loader, binary)
    for path in [entry, executable, root / "bin/wineserver", unix / "ntdll.so", unix / "win32u.so",
                 unix / "winemac.so", unix / "libcrossarchitecture.so", root / "lib/external/libd3dshared.dylib",
                 root / "lib/external/CrossArchitecture.framework/Versions/A/CrossArchitecture",
                 root / "lib/external/D3DMetal.framework/Versions/A/D3DMetal"]:
        arch = "arm64e" if path.name == "CrossArchitecture" else "arm64"
        subprocess.run(["lipo", "-verify_arch", arch, path], check=True)
    inf = (root / "share/wine/wine.inf").read_text()
    require(r'HKLM,Software\Microsoft\Wow64\amd64,,2,"libcrossarchitecture.dll"' in inf.splitlines(), "Wrong emulator")
    check_pe(windows / "libcrossarchitecture.dll", 0x8664)
    for name in RENDER:
        check_pe(windows / (name + ".dll"), 0xaa64)
        require((unix / (name + ".so")).resolve(strict=True) ==
                (root / "lib/external/libd3dshared.dylib").resolve(strict=True), name)
    for name in ("ntdll.dll", "kernelbase.dll", "wineboot.exe", "win32u.dll", "user32.dll"):
        check_pe(windows / name, 0xaa64)
    for link in root.rglob("*"):
        if link.is_symlink():
            require(link.resolve(strict=True).is_relative_to(root.resolve()), link)


def assemble(work, dest):
    require(digest(work / "src.tar.xz") == SOURCE_SHA, "Unexpected Wine archive")
    count = check_translator(work)
    shutil.copytree(work / "stage", dest, symlinks=True)
    for folder in ("lib", "lib/wine", "lib/wine/aarch64-unix", "lib/wine/aarch64-windows",
                   "bin", "share"):
        path = dest / folder
        require(path.is_dir() and not path.is_symlink(), path)
    # install-lib only copies the program, Info.plist and PkgInfo. Preserve
    # the complete linker output including the signature's resource envelope.
    app = dest / LOADER
    shutil.rmtree(app)
    shutil.copytree(work / "out/loader/wine.app", app, symlinks=True)
    lib = dest / "lib"
    unix = lib / "wine/aarch64-unix"
    windows = lib / "wine/aarch64-windows"
    shutil.copytree(GPTK / "external", lib / "external", symlinks=True,
                    ignore=shutil.ignore_patterns(".DS_Store"))
    for name in RENDER + (TRANSLATOR,):
        dll = name + ".dll"
        (windows / dll).unlink(missing_ok=True)
        shutil.copy2(GPTK / "wine/aarch64-windows" / dll, windows / dll)
        so = unix / (name + ".so")
        so.unlink(missing_ok=True)
        if name == TRANSLATOR:
            shutil.copy2(GPTK / "wine/aarch64-unix" / so.name, so)
        else:
            so.symlink_to("../../external/libd3dshared.dylib")
    notices = dest / "share/licenses"
    notices.mkdir()
    for file in ("COPYING.LIB", "LICENSE", "AUTHORS"):
        shutil.copy2(work / "src" / file, notices)
    for file in ("License.rtf", "Acknowledgements.rtf", "Read Me.rtf"):
        shutil.copy2(GPTK / file, notices)
    inspect(dest)
    subprocess.run(["codesign", "--verify", "--strict", app], check=True)
    metadata = {
        "wine": "11.23", "source": "CrossOver Preview 20261211", "sourceSHA256": SOURCE_SHA,
        "patchSHA256": digest(HERE / "miplay-arm64.patch"), "minimumMacOS": "27.0",
        "translatorExports": count, "translator": "crossarch", "graphics": "gptk4-beta4",
        "status": "development-only", "loaderSignature": "adhoc", "launchTested": False,
        "requiredEntitlement": "com.apple.developer.cross-architecture-support",
        "environmentRelativeToRoot": {"CX_APPLEGPTK_LIBD3DSHARED_PATH": "lib/external/libd3dshared.dylib"},
        "files": {str(f.relative_to(dest)): digest(f) for f in sorted(dest.rglob("*"))
                  if f.is_file() and not f.is_symlink()},
        "links": {str(f.relative_to(dest)): str(f.readlink()) for f in sorted(dest.rglob("*")) if f.is_symlink()},
    }
    (dest / "build-info.json").write_text(json.dumps(metadata, indent=2) + "\n")
    print(f"Verified {len(metadata['files'])} files and {count} translator exports. Development only.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    target = args.output.absolute()
    require(not target.exists() and not target.is_symlink(), target)
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".cx-build-", dir=target.parent) as folder:
        dest = Path(folder) / "runtime"
        assemble(args.work.resolve(), dest)
        dest.rename(target)


if __name__ == "__main__":
    main()
