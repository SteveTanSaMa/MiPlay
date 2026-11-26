#!/usr/bin/env python3
"""Exercise only the pinned Wine 11.22 release and synthetic PE programs.

For D3D11, supply the pinned YAAGL DXMT ZIP. Each run has a newly extracted
runtime and fresh prefix under /private/tmp. No installed runtime is used.
"""
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tempfile

APP = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(APP / "Tools/Graphics"))
from test_backends import run_owned, sha256, stop_server  # noqa: E402

WINE_SHA = "45480533a1b4bb7cbf6d1dc2ae05dee4546b2e655dd064b661621c3efd506ba1"
WINE_SIZE = 106_382_964
TAG = "wine-11-22-alpha1"


def require(condition, detail):
    if not condition:
        raise RuntimeError(detail)


def checked(command, root, name, *, environment=None, timeout=120):
    output = root / (name + ".log")
    result = run_owned(command, env=environment, root=root, log=output, timeout=timeout)
    require(result["exit"] == 0, f"{name} failed (exit {result['exit']}). See {output}")
    return output.read_text(errors="replace")


def prepare_fixture(root):
    probe = root / "probe.c"
    probe.write_text('#include <stdio.h>\nint main(void) { puts("MIPLAY_X64_PE_OK"); return 0; }\n')
    executable = root / "probe.exe"
    gcc = shutil.which("x86_64-w64-mingw32-gcc")
    require(gcc is not None, "MinGW x86_64-w64-mingw32-gcc is required")
    checked([gcc, "-O2", "-static", probe, "-o", executable], root, "compile-probe")
    with executable.open("rb") as stream:
        header = stream.read(64)
        require(header[:2] == b"MZ", "fixture is not PE")
        stream.seek(struct.unpack_from("<I", header, 0x3c)[0])
        require(stream.read(6) == b"PE\0\0\x64\x86", "fixture is not an x64 PE")
    return executable


def run_smoke(archive, dxmt, production_depth, compact):
    require(archive.stat().st_size == WINE_SIZE and sha256(archive) == WINE_SHA,
            "Wine archive size or digest does not match the pinned release")
    root = Path(tempfile.mkdtemp(prefix="miplay-arm64-smoke-", dir="/private/tmp"))
    print(f"Evidence directory: {root}", flush=True)
    (root / ".miplay-graphics-synthetic-root").write_text("Owned synthetic graphics test only.\n")
    generation = root / "generation"
    if production_depth:
        suffix = (Path("WineExperiments") / TAG / "e" / ("0" * 16) / "g" / ("0" * 36) if compact else
                  Path("WineExperiments") / TAG / "environments" / ("0" * 64) / "generations" / ("0" * 36))
        production = Path.home() / "Library/Application Support/MiPlay" / suffix
        extra = len(os.fsencode(production)) - len(os.fsencode(root / suffix))
        generation = (root / ("a" * (extra - 1)) if extra > 1 else root) / suffix
    (root / "generation-path").write_text(str(generation))
    runtime, prefix = generation / "runtime", generation / "prefix"
    runtime.mkdir(parents=True)
    prefix.mkdir(mode=0o700)
    for name in ("home", "temp", "cache", "config", "data", "fex"):
        (root / name).mkdir(mode=0o700)
    report = {"archive_sha256": WINE_SHA, "scope": "fresh Wine prefix and synthetic programs only",
              "runtime_root_path_bytes": len(os.fsencode(runtime)), "production_depth": production_depth,
              "success": False}
    report_path = root / "results.json"
    server_used = False
    graphics_tool = None
    environment = {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": str(root / "home"),
        "TMPDIR": str(root / "temp") + "/", "WINEPREFIX": str(prefix),
        "XDG_CACHE_HOME": str(root / "cache"), "XDG_CONFIG_HOME": str(root / "config"),
        "XDG_DATA_HOME": str(root / "data"), "FEX_APP_CONFIG_LOCATION": str(root / "fex"),
        "WINEDLLOVERRIDES": "winemenubuilder.exe=d;winebus.sys=d;winehid.sys=d;mscoree,mshtml=d",
        "WINEDEBUG": "fixme-all,err-unwind,+loaddll", "SDL_JOYSTICK_HIDAPI": "0",
        "LANG": "zh_CN.UTF-8", "LC_ALL": "zh_CN.UTF-8", "LC_CTYPE": "zh_CN.UTF-8",
        "LC_MESSAGES": "zh_CN.UTF-8", "LANGUAGE": "zh_CN:zh",
    }
    try:
        # The bytes above are an identity-pinned, previously inventoried archive.
        checked(["/usr/bin/tar", "-xf", archive, "-C", runtime, "--strip-components", "1"],
                root, "extract")
        binary = runtime / "bin/wine"
        checked(["/usr/bin/codesign", "--verify", "--strict", binary], root, "signature")
        architecture = checked(["/usr/bin/lipo", "-archs", binary], root, "architecture").strip()
        require(architecture == "arm64", f"unexpected native loader architecture: {architecture}")
        report["loader_architecture"] = architecture
        version = checked([binary, "--version"], root, "version", environment=environment).strip()
        require(version.startswith("wine-11.22"), f"unexpected Wine version: {version}")
        report["version"] = version
        server_used = True
        checked([binary, "wineboot", "-u"], root, "wineboot", environment=environment)
        require((prefix / "drive_c/windows/system32").is_dir(), "wineboot did not create system32")
        cmd = checked([binary, "cmd", "/c", "echo MIPLAY_CMD_OK"], root, "cmd", environment=environment)
        require("MIPLAY_CMD_OK" in cmd, "cmd acknowledgment missing")
        probe = prepare_fixture(root)
        result = checked([binary, probe], root, "x64-probe", environment=environment)
        require("MIPLAY_X64_PE_OK" in result, "x64 PE did not execute")
        report["x64_pe_executed"] = True
        report["fex_arm64ec_loaded"] = "libarm64ecfex.dll" in result.casefold()
        report["xtajit64_loaded"] = "xtajit64.dll" in result.casefold()
        if dxmt is not None:
            stop_server(runtime, prefix, environment, root)
            # Foundation treats the two /tmp aliases as equal. Use the same
            # canonical spelling here as the production Swift deployment.
            marker = {"schema": 1, "tag": TAG, "runtimePath": str(runtime).removeprefix("/private"), "gameID": "isolated-test"}
            (prefix / ".miplay-experimental-prefix.json").write_text(json.dumps(marker))
            graphics_tool = prepare_graphics_tool(root)
            checked([graphics_tool, "stage", root, dxmt], root, "dxmt-stage")
            run_graphics(root, runtime, environment, report)
        report["success"] = True
    except BaseException as error:
        report["error"] = str(error)
        raise
    finally:
        try:
            if server_used:
                report["wineserver_cleanup"] = stop_server(runtime, prefix, environment, root)
            if graphics_tool is not None:
                checked([graphics_tool, "recover", root, dxmt], root, "dxmt-recover")
                report["dxmt_recovered"] = True
        except BaseException as error:
            report["success"] = False
            report["cleanup_error"] = str(error)
            raise
        finally:
            report_path.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
            print(report_path, flush=True)


def prepare_graphics_tool(root):
    tool = root / "stage-dxmt"
    graphics = APP / "MiPlay/Infrastructure/Graphics"
    sophon = APP / "MiPlay/Infrastructure/Sophon"
    zstd = root / "zstd.o"
    checked(["/usr/bin/clang", "-O2", "-c", sophon / "Zstd/zstddeclib.c", "-o", zstd],
            root, "compile-zstd")
    checked(["xcrun", "swiftc", "-swift-version", "6", "-parse-as-library",
             Path(__file__).with_name("stage_dxmt.swift"), graphics / "DXMTReleaseArchive.swift",
             graphics / "ExperimentalDXMTComponentStore.swift", graphics / "ExperimentalD3D12ComponentStore.swift",
             graphics / "ExperimentalDXMTDeployment.swift", sophon / "SophonProtocol.swift", zstd,
             "-o", tool], root, "compile-dxmt-tool")
    return tool


def run_graphics(root, runtime, environment, report):
    fixture = root / "d3d11_present_fixture.exe"
    compiler = shutil.which("x86_64-w64-mingw32-g++")
    require(compiler is not None, "MinGW x86_64-w64-mingw32-g++ is required")
    checked([compiler, "-std=c++17", "-O2", "-static", "-static-libgcc", "-static-libstdc++",
             APP / "Tools/LSFG/d3d11_present_fixture.cpp", "-o", fixture,
             "-ld3d11", "-ldxgi", "-ld3dcompiler", "-lwinmm", "-luuid"], root, "compile-d3d11")
    log = root / "d3d11.log"
    env = dict(environment, CX_ACTIVE_GRAPHICS_BACKEND="dxmt", DXMT_ENABLE_NVEXT="0")
    env["WINEDLLOVERRIDES"] += ";nvapi64,nvngx=d"
    result = run_owned([runtime / "bin/wine", fixture, 180, 30, "foreground"], env=env,
                       root=root, log=log, timeout=70, inspect=True)
    output = log.read_text(errors="replace")
    match = re.search(r"FIXTURE_DONE presented=(\d+)", output)
    report["d3d11"] = result | {"presented": int(match[1]) if match else None}
    require(result["exit"] == 0 and match and int(match[1]) == 180,
            f"D3D11 draw/Present test failed. See {log}")
    expected_bridge = str(runtime / "lib/wine/aarch64-unix/winemetal.so")
    require(expected_bridge in result["mapped_graphics_modules"], f"DXMT bridge mapping was not observed. See {log}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--wine-archive", type=Path, required=True)
    parser.add_argument("--dxmt-archive", type=Path)
    parser.add_argument("--production-depth", action="store_true", help="match the installed generation path's length and nested structure")
    parser.add_argument("--compact", action="store_true", help="use the candidate shorter production generation path")
    arguments = parser.parse_args()
    run_smoke(arguments.wine_archive.resolve(strict=True),
              arguments.dxmt_archive.resolve(strict=True) if arguments.dxmt_archive else None,
              arguments.production_depth or arguments.compact, arguments.compact)


if __name__ == "__main__":
    main()
