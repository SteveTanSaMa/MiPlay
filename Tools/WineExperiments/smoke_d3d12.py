#!/usr/bin/env python3
"""Run a synthetic AMD64 Direct3D 12 probe in a private ARM64 Wine 11.22 prefix."""

import argparse
import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

from smoke_runtime import WINE_SHA, WINE_SIZE, checked, require
from test_backends import MARKER, replace_file, require_owned, run_owned, sha256, stop_server

VKD3D_SHA = "ba78fe200fd800ba9385b11b9d7c403a515429625d8278b19eaa7457d1326311"
MOLTENVK_SHA = "b9b1fe1bcea6f1005e9856473ee755afca2c343d8148cb1bf6e06006bccfc5eb"
VKD3D_FILES = (
    "aarch64-windows/d3d12.dll",
    "aarch64-windows/d3d12core.dll",
    "x86_64-windows/dxgi.dll",
    "x86_64-windows/d3d10core.dll",
    "x86_64-windows/d3d11.dll",
    "vkd3d.conf",
    "dxvk.conf",
)
MOLTENVK_FILES = ("libMoltenVK.dylib", "libmetalirconverter.dylib", "libdxbcconverter.dylib", "MoltenVK_icd.json")


def extract_components(archive, directory, archive_root, names, root):
    directory.mkdir()
    checked(["/usr/bin/tar", "-xf", archive, "-C", directory, "--strip-components", "1",
             *(f"{archive_root}/{name}" for name in names)], root, f"extract-{directory.name}")
    for name in names:
        item = directory / name
        require_owned(item, root)
        require(item.is_file() and not item.is_symlink(), f"invalid archive member: {name}")


def copied_gpu_buffer(result, log):
    return (result["exit"] == 0 and "D3D12_PROBE_DONE" in log and
            "GPU CopyBufferRegion readback sees 256 bytes, match=yes" in log)


def run_smoke(wine, vkd3d, moltenvk):
    require(wine.stat().st_size == WINE_SIZE and sha256(wine) == WINE_SHA, "Wine archive differs from the pinned release")
    require(sha256(vkd3d) == VKD3D_SHA, "VKD3D archive differs from the pinned ARM64 release")
    require(sha256(moltenvk) == MOLTENVK_SHA, "MoltenVK archive differs from the pinned release")
    require(shutil.which("zstd") is not None, "This standalone tar-based probe requires the zstd CLI")
    compiler = shutil.which("x86_64-w64-mingw32-g++")
    require(compiler is not None, "MinGW x86_64-w64-mingw32-g++ is required")

    root = Path(tempfile.mkdtemp(prefix="miplay-arm64-d3d12-", dir="/private/tmp"))
    print(f"Evidence directory: {root}", flush=True)
    (root / MARKER).write_text("Owned synthetic graphics test only.\n")
    runtime, prefix, packages = root / "runtime", root / "prefix", root / "packages"
    scratch = ("home", "temp", "cache", "config", "data", "fex", "fexAppConfig")
    for directory in (runtime, prefix, packages, *(root / name for name in scratch)):
        directory.mkdir(mode=0o700)
    report = {
        "source_archives": {"wine-11.22": WINE_SHA, "vkd3d-6.0-arm64": VKD3D_SHA, "moltenvk-6.0-universal": MOLTENVK_SHA},
        "host_os": subprocess.check_output(["/usr/bin/sw_vers", "-productVersion"], text=True).strip(),
        "success": False,
    }
    boot_attempted = False
    env = {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": str(root / "home"),
        "TMPDIR": str(root / "temp") + "/",
        "XDG_CACHE_HOME": str(root / "cache"),
        "XDG_CONFIG_HOME": str(root / "config"),
        "XDG_DATA_HOME": str(root / "data"),
        "FEX_APP_CONFIG_LOCATION": str(root / "fex"),
        "WINEPREFIX": str(prefix),
        "WINEDLLOVERRIDES": "winemenubuilder.exe=d;winebus.sys=d;winehid.sys=d;mscoree,mshtml=d",
        "WINEDEBUG": "-all",
        "SDL_JOYSTICK_HIDAPI": "0",
        "LC_ALL": "zh_CN.UTF-8",
    }
    try:
        checked(["/usr/bin/tar", "-xf", wine, "-C", runtime, "--strip-components", "1"], root, "extract-wine")
        binary = runtime / "bin/wine"
        checked(["/usr/bin/codesign", "--verify", "--strict", binary], root, "wine-signature")
        require(checked(["/usr/bin/lipo", "-archs", binary], root, "wine-architecture").strip() == "arm64",
                "Wine loader is not thin ARM64")
        report["wine_version"] = checked([binary, "--version"], root, "wine-version", environment=env).strip()
        require(report["wine_version"] == "wine-11.22", "unexpected Wine version")

        dlls, bridge = packages / "vkd3d", packages / "moltenvk"
        extract_components(vkd3d, dlls, "vkd3d-proton-v6.0-arm64", VKD3D_FILES, root)
        extract_components(moltenvk, bridge, "moltenvk-v6.0-universal", MOLTENVK_FILES, root)
        bridge_binary = bridge / "libMoltenVK.dylib"
        checked(["/usr/bin/codesign", "--verify", "--strict", bridge_binary], root, "moltenvk-signature")
        load_commands = checked(["/usr/bin/otool", "-arch", "arm64", "-l", bridge_binary], root, "moltenvk-arm64")
        uuid = re.search(r"cmd LC_UUID\s+cmdsize \d+\s+uuid ([0-9A-F-]{36})", load_commands)
        require(uuid is not None, "MoltenVK ARM64 UUID unavailable")
        report["moltenvk_arm64_uuid"] = uuid[1]

        fixture = root / "d3d12-probe.exe"
        checked([compiler, "-O2", "-static", Path(__file__).with_name("d3d12_probe.cpp"), "-o", fixture,
                 "-ld3d12", "-ldxgi", "-ldxguid", "-luuid"], root, "compile-probe")
        require("x86-64" in checked(["/usr/bin/file", "-b", fixture], root, "probe-architecture"),
                "probe is not an AMD64 PE")

        boot_attempted = True
        checked([binary, "wineboot", "-u"], root, "wineboot", environment=env, timeout=180)
        stop_server(runtime, prefix, env, root)
        system32 = prefix / "drive_c/windows/system32"
        require_owned(system32, root)
        require((system32 / "kernel32.dll").is_file(), "Wine prefix did not initialise")
        for name in VKD3D_FILES:
            if name.endswith(".dll"):
                replace_file(dlls / name, system32 / Path(name).name)

        icd = str(bridge / "MoltenVK_icd.json")
        probe_env = dict(env, VK_DRIVER_FILES=icd, VK_ICD_FILENAMES=icd, VK_LOADER_DEBUG="error,warn,driver",
                         VKD3D_DEBUG="info", DXVK_LOG_LEVEL="info", DYLD_PRINT_LIBRARIES="1", VKD3D_METALFX_SPATIAL="0",
                         VKD3D_CONFIG_FILE="Z:" + str(dlls / "vkd3d.conf"), DXVK_CONFIG_FILE="Z:" + str(dlls / "dxvk.conf"))
        probe_env["WINEDLLOVERRIDES"] += ";d3d12,d3d12core,dxgi,d3d11,d3d10core=n"
        icd_log = root / "stock-vulkan-loader.log"
        try:
            stock = run_owned([binary, fixture], env=probe_env, root=root, log=icd_log, timeout=45)
        except subprocess.TimeoutExpired:
            stock = {"exit": None, "watchdog_timeout": True, "log": str(icd_log)}
        stock_log = icd_log.read_text(errors="replace")
        if copied_gpu_buffer(stock, stock_log):
            stock["outcome"] = "gpu_copy_completed"
        elif stock["exit"] == 10 and "does not enumerate portability drivers" in stock_log:
            stock["outcome"] = "portability_icd_rejected"
        else:
            stock["outcome"] = "other_failure"
        report["stock_vulkan_loader"] = stock

        stop_server(runtime, prefix, env, root)
        for library in ("libvulkan.dylib", "libvulkan.1.dylib"):
            (bridge / library).symlink_to(bridge_binary.name)
        direct_log = root / "direct-moltenvk.log"
        report["direct_moltenvk"] = run_owned([binary, fixture], env=dict(probe_env, DYLD_LIBRARY_PATH=str(bridge)),
                                              root=root, log=direct_log, timeout=45)
        evidence = direct_log.read_text(errors="replace")
        require(copied_gpu_buffer(report["direct_moltenvk"], evidence),
                "direct MoltenVK did not complete the D3D12 buffer copy and readback")
        require(f"<{uuid[1]}> {bridge_binary}" in evidence, "did not observe the ARM64 MoltenVK slice")
        require(stock["outcome"] != "other_failure", "unexpected result for the stock Vulkan loader control")
        report["success"] = True
    finally:
        try:
            if boot_attempted:
                report["wineserver_cleanup"] = stop_server(runtime, prefix, env, root)
            for directory in (runtime, prefix, packages, *(root / name for name in scratch)):
                require_owned(directory, root)
                shutil.rmtree(directory)
        except Exception as error:
            report["success"] = False
            report["cleanup_error"] = str(error)
            raise
        finally:
            summary = root / "results.json"
            summary.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
            print(summary, flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--wine-archive", type=Path, required=True)
    parser.add_argument("--vkd3d-archive", type=Path, required=True)
    parser.add_argument("--moltenvk-archive", type=Path, required=True)
    args = parser.parse_args()
    run_smoke(args.wine_archive.resolve(), args.vkd3d_archive.resolve(), args.moltenvk_archive.resolve())
