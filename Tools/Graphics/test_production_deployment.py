#!/usr/bin/env python3
"""Exercise production Swift graphics import/deployment with the private fixture.

Reuses a completed test_backends.py root; never makes another Wine clone. The
Swift helper is compiled from current production sources, hashes are recorded,
and every deployment is recovered after the private wineserver has stopped.
"""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys

import test_backends as smoke


SOURCES = (
    "MiPlay/Infrastructure/FileSystem/StreamingFileHasher.swift",
    "MiPlay/Infrastructure/Persistence/GraphicsBackend.swift",
    "MiPlay/Infrastructure/Graphics/GraphicsComponentStore.swift",
    "MiPlay/Infrastructure/Graphics/GraphicsRuntimeDeployment.swift",
    "MiPlay/Infrastructure/Graphics/GraphicsLaunchEnvironment.swift",
    "Tools/Graphics/backend_fixture.swift",
)
MODULES = (*smoke.GRAPHICS_PE, "atidxx64.dll")


def snapshot(runtime, prefix):
    result = {}
    for label, directory, names in (
        ("windows", runtime / "lib/wine/x86_64-windows", MODULES),
        ("unix", runtime / "lib/wine/x86_64-unix", tuple(n.removesuffix(".dll") + ".so" for n in MODULES)),
        ("prefix", prefix / "drive_c/windows/system32", MODULES),
    ):
        for name in names:
            path = directory / name
            if path.is_symlink():
                result[f"{label}/{name}"] = {"kind": "link", "target": os.readlink(path)}
            elif path.is_file():
                result[f"{label}/{name}"] = {"kind": "file", "sha256": smoke.sha256(path)}
            else:
                result[f"{label}/{name}"] = {"kind": "absent"}
    return result


def helper_call(helper, arguments, root, log):
    smoke.require_owned(helper, root)
    smoke.require_owned(log.parent, root)
    result = subprocess.run([str(helper), *map(str, arguments)], capture_output=True, text=True, timeout=90)
    log.write_text(result.stdout + result.stderr)
    if result.returncode:
        raise RuntimeError(f"production helper failed; see {log}")
    return json.loads(result.stdout)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", required=True, type=Path, help="completed, marked test_backends.py output root")
    parser.add_argument("--gptk", type=Path, help="defaults to the existing private GPTK copy")
    parser.add_argument("--dxmt", type=Path, default=smoke.APP / "RuntimeAssets/dxmt")
    parser.add_argument("--frames", type=int, default=180)
    parser.add_argument("--evidence-name", default="production-deployment")
    args = parser.parse_args()
    if not 120 <= args.frames <= 600:
        parser.error("frames must be 120..600")
    root = args.root.expanduser().resolve()
    if not root.is_relative_to(Path("/tmp").resolve()) or root == Path("/tmp").resolve():
        parser.error("root must be a dedicated directory below /tmp")
    if (root / smoke.MARKER).read_text() != "Owned synthetic graphics test only.\n":
        parser.error("missing exact synthetic-test ownership marker")
    runtime, prefix, fixture = root / "runtime", root / "prefix", root / "d3d11_present_fixture.exe"
    for path in (runtime, prefix, fixture):
        smoke.require_owned(path, root)
    if (prefix / ".miplay-graphics-deployment").exists():
        parser.error("recover the previous production deployment before starting a new run")
    if not re.fullmatch(r"production-deployment[a-zA-Z0-9_-]*", args.evidence_name):
        parser.error("evidence name must be a simple production-deployment-prefixed directory name")
    evidence = root / args.evidence_name
    if evidence.exists():
        parser.error("evidence already exists; retain it and choose a new --evidence-name")
    evidence.mkdir()
    original = json.loads((root / "results.json").read_text())
    source_runtime = Path(original["source_runtime"])
    source_inventory = smoke.source_inventory(source_runtime)
    hashes = {name: smoke.sha256(smoke.APP / name) for name in SOURCES}
    helper = evidence / "backend_fixture"
    compile_result = subprocess.run(["/usr/bin/xcrun", "swiftc", "-parse-as-library", "-swift-version", "5", "-O",
        *[str(smoke.APP / path) for path in SOURCES], "-o", str(helper)], capture_output=True, text=True, timeout=120)
    (evidence / "compile.log").write_text(compile_result.stdout + compile_result.stderr)
    if compile_result.returncode:
        raise RuntimeError(f"Swift helper compilation failed; see {evidence / 'compile.log'}")
    if hashes != {name: smoke.sha256(smoke.APP / name) for name in SOURCES}:
        raise RuntimeError("production sources changed during compilation; do not run mixed-revision acceptance")
    base = {key: value for key, value in os.environ.items() if not
        (key.startswith(("WINE", "CX_", "DYLD_", "LSFGM_", "MIPLAY_", "D3DM", "DXMT_", "DXVK_", "MTL_", "METAL_", "VK_"))
         or key == "DISABLE_LSFGM")}
    base.update(WINEPREFIX=str(prefix), WINEARCH="win64", WINEDLLOVERRIDES="winemenubuilder.exe=d",
        WINEDEBUG="fixme-all,err-unwind,+loaddll", LANG="zh_CN.UTF-8", LC_ALL="zh_CN.UTF-8",
        LC_CTYPE="zh_CN.UTF-8", LC_MESSAGES="zh_CN.UTF-8", LANGUAGE="zh_CN:zh",
        XDG_CACHE_HOME=str(root / "cache"), XDG_CONFIG_HOME=str(root / "config"), TMPDIR=str(root / "temp") + "/",
        MIPLAY_FIXTURE_WIDTH="640", MIPLAY_FIXTURE_HEIGHT="360")
    smoke.stop_server(runtime, prefix, base, root)
    before = snapshot(runtime, prefix)
    report = {"scope": "production Swift Store + Deployment + Environment, synthetic D3D11, LSFG disabled",
        "production_source_sha256": hashes, "compiled_helper_sha256": smoke.sha256(helper),
        "root": str(root), "original_runtime": str(source_runtime), "baseline_graphics": before, "cases": []}
    try:
        for label, backend, vendor in (("dxmt-before", "dxmt", False), ("gptk", "gptk", False),
                                       ("gptk-vendor", "gptk", True), ("dxmt-after", "dxmt", False)):
            result = {"label": label, "backend": backend, "vendor_extensions": vendor}
            try:
                source = args.dxmt.expanduser().resolve() if backend == "dxmt" else (args.gptk.expanduser().resolve() if args.gptk else root / "gptk")
                helper_arguments = ["stage", root, backend, source] + (["--vendor-extensions"] if vendor else [])
                stage = helper_call(helper, helper_arguments, root, evidence / f"{label}-stage.log")
                result["production_stage"] = stage
                env = dict(base, **stage["environment"])
                result.update(smoke.run_owned([runtime / "bin/wine", fixture, args.frames, "30", "foreground"],
                    env=env, root=root, log=evidence / f"{label}.log", timeout=90, inspect=True))
                text = Path(result["log"]).read_text(errors="replace")
                done = re.findall(r"FIXTURE_DONE presented=(\d+)", text)
                result["completed_frames"] = int(done[-1]) if done else 0
                mappings = result["mapped_graphics_modules"]
                component = Path(stage["componentDirectory"]).resolve()
                if vendor:
                    ngx_source = "nvngx-on-metalfx.dll" if (component / "wine/x86_64-windows/nvngx-on-metalfx.dll").is_file() else "nvngx.dll"
                    result["vendor_module_deployment"] = all(
                        smoke.sha256(directory / name) == smoke.sha256(component / "wine/x86_64-windows" / source_name)
                        for directory in (runtime / "lib/wine/x86_64-windows", prefix / "drive_c/windows/system32")
                        for name, source_name in (("nvapi64.dll", "nvapi64.dll"), ("nvngx.dll", ngx_source)))
                    result["vendor_validation_scope"] = "module byte identity and D3D11 compatibility only; no DLSS/MetalFX rendering exercised"
                result["apple_framework_loaded"] = any(str(component / "external/D3DMetal.framework") in p for p in mappings)
                result["apple_bridge_loaded"] = str(component / "external/libd3dshared.dylib") in mappings
                result["dxmt_bridge_loaded"] = str(runtime / "lib/wine/x86_64-unix/winemetal.so") in mappings
                result["passed"] = result["exit"] == 0 and result["completed_frames"] == args.frames
                result["passed"] &= (result["apple_framework_loaded"] and result["apple_bridge_loaded"] and not result["dxmt_bridge_loaded"]) if backend == "gptk" else (result["dxmt_bridge_loaded"] and not any("D3DMetal.framework/" in p for p in mappings))
                result["passed"] &= result.get("vendor_module_deployment", True)
            except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
                result.update(passed=False, error=str(error))
            finally:
                result["owned_server_cleanup"] = smoke.stop_server(runtime, prefix, base, root)
                result["production_recovery"] = helper_call(helper, ["recover", root], root, evidence / f"{label}-recover.log")
                result["recovered_exact_baseline"] = snapshot(runtime, prefix) == before
                result["journal_removed"] = not (prefix / ".miplay-graphics-deployment").exists()
                result["passed"] = result.get("passed", False) and result["recovered_exact_baseline"] and result["journal_removed"]
                report["cases"].append(result)
                (evidence / "results.json").write_text(json.dumps(report, indent=2) + "\n")
            print(f"{label}: {'PASS' if result['passed'] else 'FAIL'} frames={result.get('completed_frames', 0)} recovery={result['recovered_exact_baseline']}", flush=True)
            if not result["passed"]:
                break
    finally:
        report["original_runtime_unchanged"] = smoke.source_inventory(source_runtime) == source_inventory
        report["production_sources_unchanged_during_test"] = hashes == {name: smoke.sha256(smoke.APP / name) for name in SOURCES}
        report["passed"] = (len(report["cases"]) == 4 and all(case["passed"] for case in report["cases"])
                            and report["original_runtime_unchanged"] and report["production_sources_unchanged_during_test"])
        (evidence / "results.json").write_text(json.dumps(report, indent=2) + "\n")
        print(f"Evidence: {evidence / 'results.json'}", flush=True)
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        print(f"Production deployment smoke failed: {error}", file=sys.stderr)
        sys.exit(1)
