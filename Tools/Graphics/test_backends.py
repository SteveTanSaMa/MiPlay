#!/usr/bin/env python3
"""Opt-in DXMT -> GPTK -> DXMT D3D11 loading smoke test.

Uses one APFS-cloned Wine runtime, a new private prefix and a synthetic fixture
under /tmp. Never stages into the source Wine, a game, or App Support. Apple's
redist/lib is supplied locally; this script downloads no components. Passing
proves device creation, draw/Present completion and observed module identity,
not real-game compatibility, image quality or relative performance.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time


APP = Path(__file__).resolve().parents[2]
MARKER = ".miplay-graphics-synthetic-root"
DXMT_PE = ("d3d10core.dll", "d3d11.dll", "dxgi.dll", "winemetal.dll")
GRAPHICS_PE = (*DXMT_PE, "d3d10.dll", "d3d12.dll", "d3d12core.dll",
               "nvapi64.dll", "nvngx.dll", "nvngx-on-metalfx.dll")
GRAPHICS_UNIX = tuple(name.removesuffix(".dll") + ".so" for name in GRAPHICS_PE)


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def private_root(requested):
    root = (requested.expanduser() if requested else Path(tempfile.mkdtemp(
        prefix="MiPlay-Graphics-Wine-", dir="/tmp"))).resolve()
    if not root.is_relative_to(Path("/tmp").resolve()) or root == Path("/tmp").resolve():
        raise ValueError("test output must be a dedicated directory under /tmp")
    if root.exists() and any(root.iterdir()):
        raise ValueError("use a new empty output directory for each test")
    root.mkdir(parents=True, exist_ok=True)
    (root / MARKER).write_text("Owned synthetic graphics test only.\n")
    return root


def require_owned(path, root):
    if not (root / MARKER).is_file() or not path.resolve().is_relative_to(root):
        raise ValueError(f"path is not inside the owned test root: {path}")


def replace_file(source, destination):
    # Do not follow prefix or runtime symlinks when replacing a DLL.
    if destination.exists() or destination.is_symlink():
        destination.unlink()
    destination.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(source, destination, follow_symlinks=True)


def remove_file(path):
    if path.exists() or path.is_symlink():
        path.unlink()


def graphics_mappings(pid, root):
    """Inspect this Popen and its current descendants, never global game PIDs."""
    result = subprocess.run(["/bin/ps", "-axo", "pid=,ppid="], capture_output=True, text=True, timeout=5)
    children = {}
    for line in result.stdout.splitlines():
        fields = line.split()
        if len(fields) == 2:
            child, parent = map(int, fields)
            children.setdefault(parent, []).append(child)
    seen, todo, paths = set(), [pid], set()
    while todo:
        current = todo.pop()
        if current in seen:
            continue
        seen.add(current)
        todo.extend(children.get(current, []))
        result = subprocess.run(["/usr/sbin/lsof", "-Fn", "-p", str(current)],
                                capture_output=True, text=True, timeout=5)
        for line in result.stdout.splitlines():
            if not line.startswith("n/"):
                continue
            path = Path(line[1:])
            if (any(name in str(path) for name in (
                    "winemetal.so", "d3d11.dll", "dxgi.dll", "libd3dshared.dylib", "D3DMetal.framework/D3DMetal",
                    "D3DMetal.framework/Versions/A/D3DMetal"))
                    and path.resolve().is_relative_to(root)):
                paths.add(str(path))
    return paths


def run_owned(command, *, env, root, log, timeout=90, inspect=False):
    require_owned(log.parent, root)
    started = time.monotonic()
    mappings = set()
    timed_out = False
    with log.open("wb") as stream:
        process = subprocess.Popen([str(value) for value in command], env=env, cwd=root,
                                   stdout=stream, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            while process.poll() is None:
                remaining = timeout - (time.monotonic() - started)
                if remaining <= 0:
                    timed_out = True
                    raise subprocess.TimeoutExpired(command, timeout)
                try:
                    process.wait(timeout=min(0.7, remaining))
                except subprocess.TimeoutExpired:
                    if inspect:
                        mappings.update(graphics_mappings(process.pid, root))
        finally:
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGTERM)
                try:
                    process.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    os.killpg(process.pid, signal.SIGKILL)
                    process.wait(timeout=3)
    return {"exit": process.returncode, "watchdog_timeout": timed_out,
            "seconds": round(time.monotonic() - started, 3), "log": str(log),
            "mapped_graphics_modules": sorted(mappings)}


def stop_server(runtime, prefix, env, root):
    require_owned(runtime, root)
    require_owned(prefix, root)
    command_env = dict(env, WINEPREFIX=str(prefix))
    # WINEPREFIX selects only the private server; no global process-name kill.
    killed = run_owned([runtime / "bin/wineserver", "-k"], env=command_env, root=root,
                       log=root / "owned-prefix-stop.log", timeout=15)
    waited = run_owned([runtime / "bin/wineserver", "-w"], env=command_env, root=root,
                       log=root / "owned-prefix-wait.log", timeout=15)
    # Wine returns 1 for -k when the selected server has already exited.
    # A successful -w is the terminal fact needed before changing its files.
    if killed["exit"] not in (0, 1) or waited["exit"]:
        raise RuntimeError("could not drain the test's private wineserver")
    return {"kill_exit": killed["exit"], "wait_exit": waited["exit"]}


def source_inventory(runtime):
    return {str(path.relative_to(runtime)): sha256(path)
            for directory, names in (("x86_64-windows", GRAPHICS_PE), ("x86_64-unix", GRAPHICS_UNIX))
            for name in names for path in (runtime / "lib/wine" / directory / name,)
            if path.is_file()}


def snapshot_baseline(runtime, root):
    baseline = root / "baseline"
    for directory, names in (("x86_64-windows", GRAPHICS_PE), ("x86_64-unix", GRAPHICS_UNIX)):
        for name in names:
            original = runtime / "lib/wine" / directory / name
            backup = original.with_name(name + ".bak")
            # The managed Wine may already contain staged DXMT. Its preserved
            # original takes priority; files without backups are retained as-is.
            source = backup if backup.is_file() else original
            if source.is_file():
                replace_file(source, baseline / directory / name)
    return baseline


def stage(backend, *, runtime, prefix, baseline, dxmt, gptk, root):
    pe = runtime / "lib/wine/x86_64-windows"
    unix = runtime / "lib/wine/x86_64-unix"
    system32 = prefix / "drive_c/windows/system32"
    for directory in (pe, unix, system32):
        require_owned(directory, root)
    # Restore/remove every file this test can own before installing the next
    # backend. This includes GPTK .so links and optional NV/NGX modules.
    for directory, names in (("x86_64-windows", GRAPHICS_PE), ("x86_64-unix", GRAPHICS_UNIX)):
        destination_dir = runtime / "lib/wine" / directory
        for name in names:
            source = baseline / directory / name
            destination = destination_dir / name
            if source.is_file():
                replace_file(source, destination)
            else:
                remove_file(destination)
    for name in GRAPHICS_PE:
        source = baseline / "x86_64-windows" / name
        if source.is_file():
            replace_file(source, system32 / name)
        else:
            remove_file(system32 / name)
    if backend == "dxmt":
        for name in DXMT_PE:
            replace_file(dxmt / name, pe / name)
        replace_file(dxmt / "winemetal.so", unix / "winemetal.so")
        replace_file(dxmt / "winemetal.dll", system32 / "winemetal.dll")
    else:
        # Preserve Apple's package verbatim. Runtime-side links reference the
        # private immutable payload and dyld resolves its own @loader_path.
        for source in sorted((gptk / "wine/x86_64-windows").glob("*.dll")):
            if source.name not in GRAPHICS_PE:
                raise ValueError(f"unexpected GPTK module, update the owned inventory: {source.name}")
            replace_file(source, pe / source.name)
        for source in sorted((gptk / "wine/x86_64-unix").glob("*.so")):
            if source.name not in GRAPHICS_UNIX:
                raise ValueError(f"unexpected GPTK unix module: {source.name}")
            remove_file(unix / source.name)
            (unix / source.name).symlink_to(source.resolve())
        # Do not activate DXMT's previously installed vendor extensions.
        for name in ("nvapi64.dll", "nvngx.dll", "nvngx-on-metalfx.dll", "winemetal.dll"):
            remove_file(system32 / name)
    return {name: sha256(pe / name) for name in GRAPHICS_PE if (pe / name).is_file()}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--wine-runtime", type=Path, default=Path.home() / "Library/Application Support/MiPlay/WineVersions/wine-crossover-11.0-1-signed")
    parser.add_argument("--dxmt", type=Path, default=APP / "RuntimeAssets/dxmt")
    parser.add_argument("--gptk", type=Path, required=True, help="Apple evaluation environment redist/lib")
    parser.add_argument("--output", type=Path)
    parser.add_argument("--frames", type=int, default=180)
    parser.add_argument("--fps", type=float, default=30)
    parser.add_argument("--compiler", default="x86_64-w64-mingw32-g++")
    args = parser.parse_args()
    if not 120 <= args.frames <= 600 or not 10 <= args.fps <= 60:
        parser.error("frames must be 120..600 and fps 10..60")
    source_runtime, dxmt, source_gptk = [path.expanduser().resolve() for path in
                                       (args.wine_runtime, args.dxmt, args.gptk)]
    for path in (source_runtime / "bin/wine", source_runtime / "bin/wineserver", dxmt / "winemetal.so",
                 source_gptk / "external/libd3dshared.dylib", source_gptk / "wine/x86_64-windows/d3d11.dll"):
        if not path.is_file():
            parser.error(f"missing input: {path}")
    root = private_root(args.output)
    runtime, prefix, gptk = root / "runtime", root / "prefix", root / "gptk"
    original_inventory = source_inventory(source_runtime)
    subprocess.run(["/bin/cp", "-cR", str(source_runtime), str(runtime)], check=True)
    subprocess.run(["/usr/bin/ditto", str(source_gptk), str(gptk)], check=True)
    baseline = snapshot_baseline(runtime, root)
    fixture = root / "d3d11_present_fixture.exe"
    compilation = subprocess.run([args.compiler, "-std=c++17", "-O2", "-static", "-static-libgcc", "-static-libstdc++",
        str(APP / "Tools/LSFG/d3d11_present_fixture.cpp"), "-o", str(fixture), "-ld3d11", "-ldxgi", "-ld3dcompiler", "-lwinmm", "-luuid"],
        capture_output=True, text=True)
    (root / "compile.log").write_text(compilation.stdout + compilation.stderr)
    if compilation.returncode:
        raise RuntimeError(f"fixture compilation failed: {root / 'compile.log'}")
    base = {key: value for key, value in os.environ.items() if not
        (key.startswith(("WINE", "CX_", "DYLD_", "LSFGM_", "MIPLAY_", "D3DM", "DXMT_", "DXVK_", "MTL_", "METAL_", "VK_"))
         or key == "DISABLE_LSFGM")}
    for sub in ("cache", "config", "temp"):
        (root / sub).mkdir()
    base.update(WINEPREFIX=str(prefix), WINEARCH="win64", WINEDLLOVERRIDES="winemenubuilder.exe=d",
                WINEDEBUG="fixme-all,err-unwind,+loaddll", LANG="zh_CN.UTF-8", LC_ALL="zh_CN.UTF-8",
                LC_CTYPE="zh_CN.UTF-8", LC_MESSAGES="zh_CN.UTF-8", LANGUAGE="zh_CN:zh",
                XDG_CACHE_HOME=str(root / "cache"), XDG_CONFIG_HOME=str(root / "config"),
                TMPDIR=str(root / "temp") + "/", MIPLAY_FIXTURE_WIDTH="640", MIPLAY_FIXTURE_HEIGHT="360")
    cases = (("dxmt-before", "dxmt", False), ("gptk-default", "gptk", False),
             ("gptk-builtin", "gptk", True), ("dxmt-after", "dxmt", False))
    report = {"scope": "synthetic 640x360 D3D11 device/draw/Present and mapping check; LSFG disabled",
              "source_runtime": str(source_runtime), "source_gptk": str(source_gptk), "root": str(root),
              "source_graphics_before": original_inventory, "cases": []}
    try:
        report["wineboot"] = run_owned([runtime / "bin/wine", "wineboot", "-u"], env=base, root=root,
                                       log=root / "wineboot.log", timeout=90)
        if report["wineboot"]["exit"] or not (prefix / "drive_c").is_dir():
            raise RuntimeError("private prefix initialization failed")
        stop_server(runtime, prefix, base, root)
        dxmt_before = None
        for label, backend, builtin in cases:
            hashes = stage(backend, runtime=runtime, prefix=prefix, baseline=baseline,
                           dxmt=dxmt, gptk=gptk, root=root)
            env = dict(base)
            if backend == "gptk":
                env.update(CX_APPLEGPTK_LIBD3DSHARED_PATH=str(gptk / "external/libd3dshared.dylib"),
                           CX_ACTIVE_GRAPHICS_BACKEND="d3dmetal", D3DM_ENABLE_METALFX="0")
                env["WINEDLLOVERRIDES"] += ";nvapi64,nvngx=d"
                if builtin:
                    env["WINEDLLOVERRIDES"] += ";d3d10,d3d11,d3d12,d3d12core,dxgi=b"
            result = run_owned([runtime / "bin/wine", fixture, args.frames, args.fps, "foreground"],
                               env=env, root=root, log=root / f"{label}.log", timeout=90, inspect=True)
            stop_server(runtime, prefix, base, root)
            output = Path(result["log"]).read_text(errors="replace")
            done = re.findall(r"FIXTURE_DONE presented=(\d+)", output)
            mappings = result["mapped_graphics_modules"]
            apple_framework = any("D3DMetal.framework/" in path for path in mappings)
            apple_bridge = str(gptk / "external/libd3dshared.dylib") in mappings
            dxmt_bridge = str(runtime / "lib/wine/x86_64-unix/winemetal.so") in mappings
            result.update(label=label, backend=backend, builtin_overrides=builtin,
                          frames=int(done[-1]) if done else 0, apple_framework_loaded=apple_framework,
                          apple_bridge_loaded=apple_bridge, dxmt_bridge_loaded=dxmt_bridge,
                          staged_pe_sha256=hashes,
                          environment={key: env[key] for key in ("WINEDLLOVERRIDES", "CX_ACTIVE_GRAPHICS_BACKEND",
                              "CX_APPLEGPTK_LIBD3DSHARED_PATH", "D3DM_ENABLE_METALFX") if key in env})
            result["passed"] = (result["exit"] == 0 and result["frames"] == args.frames
                and ((apple_framework and apple_bridge and not dxmt_bridge) if backend == "gptk"
                     else (dxmt_bridge and not apple_framework and not apple_bridge)))
            if label == "dxmt-before":
                dxmt_before = hashes
            if label == "dxmt-after":
                result["roundtrip_pe_hashes_match"] = hashes == dxmt_before
                result["passed"] &= result["roundtrip_pe_hashes_match"]
                result["gptk_unix_links_removed"] = all(not (runtime / "lib/wine/x86_64-unix" / name).is_symlink()
                    for name in GRAPHICS_UNIX if not (baseline / "x86_64-unix" / name).exists())
                result["passed"] &= result["gptk_unix_links_removed"]
            report["cases"].append(result)
            (root / "results.json").write_text(json.dumps(report, indent=2) + "\n")
            print(f"{label}: {'PASS' if result['passed'] else 'FAIL'} frames={result['frames']} apple={apple_framework} dxmt={dxmt_bridge}", flush=True)
    finally:
        try:
            report["owned_server_cleanup"] = stop_server(runtime, prefix, base, root)
        except (OSError, RuntimeError, subprocess.SubprocessError) as error:
            report["owned_server_cleanup"] = {"error": str(error)}
        report["source_graphics_after"] = source_inventory(source_runtime)
        report["source_runtime_unchanged"] = report["source_graphics_after"] == original_inventory
        report["passed"] = (len(report["cases"]) == len(cases) and all(case["passed"] for case in report["cases"])
                            and report["source_runtime_unchanged"] and "error" not in report["owned_server_cleanup"])
        (root / "results.json").write_text(json.dumps(report, indent=2) + "\n")
        print(f"Evidence: {root / 'results.json'}", flush=True)
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        print(f"Graphics smoke failed: {error}", file=sys.stderr)
        sys.exit(1)
