#!/usr/bin/env python3
"""Check the WineForge DirectWrite patch in a temporary runtime and prefix."""

import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile


def main():
    tools = Path(__file__).resolve().parent
    assets = tools.parent.parent / "RuntimeAssets/wine-fonts"
    tag = "wineforge-11.22-0.6.0.9"
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime", type=Path, default=Path.home() /
                        "Library/Application Support/MiPlay/WineExperiments" / tag / "source/runtime")
    parser.add_argument("--candidate", type=Path, default=assets / tag / "dwrite.dll")
    args = parser.parse_args()

    with tempfile.TemporaryDirectory(prefix="miplay-wine-password-mask-") as directory:
        scratch = Path(directory).resolve()
        runtime = scratch / "runtime"
        prefix = scratch / "prefix"
        probe = scratch / "password-mask-probe.exe"
        subprocess.run(["x86_64-w64-mingw32-g++", "-Wall", "-Wextra", "-Werror", "-O2",
                        "-static-libgcc", "-static-libstdc++", str(tools / "password_mask_probe.cpp"),
                        "-ldwrite", "-luuid", "-o", str(probe)], check=True, timeout=60)
        subprocess.run(["/bin/cp", "-cR", str(args.runtime.resolve()), str(runtime)], check=True, timeout=90)

        env = os.environ.copy()
        for key in ("WINEARCH", "WINEDLLPATH", "WINELOADER", "WINELOADERNOEXEC", "WINESERVER", "WINESERVERSOCKET"):
            env.pop(key, None)
        env.update(WINEPREFIX=str(prefix), WINEDEBUG="-all",
                   WINEDLLOVERRIDES="winemac.drv,winex11.drv,mshtml,mscoree,winemenubuilder.exe=d")
        wine = runtime / "bin/wine"
        wineserver = runtime / "bin/wineserver"

        def run(executable, *arguments, check=True):
            return subprocess.run([str(executable), *map(str, arguments)], env=env, cwd=scratch,
                                  check=check, timeout=60)

        def stop_server():
            run(wineserver, "-k", check=False)
            run(wineserver, "-w")

        try:
            run(wine, "wineboot", "--init")
            filename = "MiPlay-SourceHanSansCN-Regular.otf"
            shutil.copy2(assets / "SourceHanSansCN-Regular.otf", prefix / "drive_c/windows/Fonts" / filename)
            run(wine, "reg", "add", r"HKLM\Software\Microsoft\Windows NT\CurrentVersion\Fonts",
                "/v", "Source Han Sans CN (OpenType)", "/t", "REG_SZ", "/d", filename, "/f")
            print("Stock DirectWrite", flush=True)
            run(wine, probe, "stock")
            stop_server()
            shutil.copy2(args.candidate, runtime / "lib/wine/x86_64-windows/dwrite.dll")
            print("Patched DirectWrite", flush=True)
            run(wine, probe, "patched")
        finally:
            stop_server()


if __name__ == "__main__":
    main()
