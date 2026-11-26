#!/usr/bin/env python3
"""Run only synthetic executables in a temporary cloned runtime and new prefix."""
import argparse
import os
import subprocess
import sys
import tempfile
from pathlib import Path

TOOLS = Path(__file__).resolve().parent
sys.path.insert(0, str(TOOLS.parent / "WineCompatibility"))
from wine_catalog import ASSETS, default_tag, installed_root, load_profile, relative_path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runtime", nargs="?", type=Path)
    parser.add_argument("patched", nargs="?", type=Path, help="replacement PE to compare with the stock runtime")
    parser.add_argument("--runtime-tag", help="approved runtime tag (defaults to the CrossOver recipe)")
    parser.add_argument("--upstream-fixed", action="store_true", help="verify the unmodified runtime already exits")
    args = parser.parse_args()
    if args.upstream_fixed and args.patched:
        parser.error("--upstream-fixed verifies only the stock runtime")
    try:
        tag = args.runtime_tag or default_tag("crossover")
        support = Path.home() / "Library/Application Support/MiPlay"
        runtime = args.runtime or installed_root(support, tag)
        patched = args.patched
        if not args.upstream_fixed and patched is None:
            patched = ASSETS / relative_path(load_profile(tag)["artifacts"]["exit"])
    except (OSError, ValueError, KeyError) as error:
        parser.error(str(error))
    with tempfile.TemporaryDirectory(prefix="miplay-wine-exit-test-") as temp:
        root = Path(temp)
        clone = root / "runtime"
        subprocess.run(["cp", "-cR", str(runtime), str(clone)], check=True)
        wine, server = clone / "bin/wine", clone / "bin/wineserver"
        pe = clone / "lib/wine/x86_64-windows/ntdll.dll"
        env = {key: value for key, value in os.environ.items() if not key.startswith(("WINE", "DYLD_", "MIPLAY_"))}
        env.update(WINEPREFIX=str(root / "prefix"), WINEDEBUG="-all",
                   WINEDLLOVERRIDES="winemenubuilder.exe=d;mscoree,mshtml=d", WINEMSYNC="1")
        subprocess.run(["x86_64-w64-mingw32-gcc", "-O2", "-DBUILD_PROBE_DLL", "-shared", str(TOOLS / "shutdown_probe.c"), "-o", str(root / "shutdown_probe.dll")], check=True)
        subprocess.run(["x86_64-w64-mingw32-gcc", "-O2", str(TOOLS / "shutdown_probe.c"), "-o", str(root / "shutdown_probe.exe")], check=True)

        def stop():
            subprocess.run([str(server), "-k"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10)
            subprocess.run([str(server), "-w"], env=env, timeout=10, check=True)

        def run(arguments, timeout=15):
            return subprocess.run([str(wine), *arguments], cwd=root, env=env, capture_output=True, text=True, timeout=timeout)

        def verify_cleanup(label, should_exit):
            smoke = run(["cmd", "/c", "exit", "0"])
            assert smoke.returncode == 0, smoke.stdout + smoke.stderr
            normal = run([str(root / "shutdown_probe.exe"), "normal"])
            assert normal.returncode == 0 and "normal cleanup waited" in normal.stdout, normal.stdout + normal.stderr
            print(f"{label}: cmd smoke and normal callback wait passed", flush=True)
            process = subprocess.Popen([str(wine), str(root / "shutdown_probe.exe")], cwd=root, env=env,
                                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            try:
                stdout, stderr = process.communicate(timeout=8)
            except subprocess.TimeoutExpired:
                stop()
                stdout, stderr = process.communicate(timeout=10)
                assert not should_exit, f"{label}: process still hung\n{stdout}{stderr}"
                assert "process detach: cleanup begin" in stdout and "cleanup finished" not in stdout, stdout + stderr
                print(f"{label}: reproduced DLL_PROCESS_DETACH infinite callback wait", flush=True)
                return
            assert should_exit, f"{label}: unexpectedly exited\n{stdout}{stderr}"
            assert process.returncode == 0 and "process detach: cleanup finished" in stdout, stdout + stderr
            print(f"{label}: DLL_PROCESS_DETACH cleanup completed and process exited", flush=True)

        try:
            smoke = run(["wineboot", "-u"], 60)
            assert smoke.returncode == 0, smoke.stdout + smoke.stderr
            stop()
            verify_cleanup("stock", args.upstream_fixed)
            if args.upstream_fixed:
                return
            original = pe.read_bytes()
            # Never replace a mapped file: drain this isolated server first.
            stop()
            pe.unlink()
            pe.write_bytes(patched.read_bytes())
            verify_cleanup("patched", True)
            # Restore the stock PE inside the clone and confirm ordinary launch still works.
            stop()
            pe.unlink()
            pe.write_bytes(original)
            restored = run(["cmd", "/c", "exit", "0"])
            assert restored.returncode == 0, restored.stdout + restored.stderr
            print("restored stock: cmd smoke passed", flush=True)
        finally:
            stop()


if __name__ == "__main__":
    main()
