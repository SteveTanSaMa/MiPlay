#!/usr/bin/env python3
"""Opt-in concurrent DXMT/GPTK isolation acceptance using production storage.

Reuses a marked test_backends.py root. Two private environments are published
by the production Swift filesystem builder, never by a Python reimplementation.
Only synthetic D3D11 programs run. No real game or user prefix is opened.
Provider/orchestrator lifecycle tests remain separate from this filesystem,
registry, renderer-loading and selected-wineserver cleanup acceptance.
"""
import argparse
import json
import os
from pathlib import Path
import re
import selectors
import signal
import subprocess
import sys
import time

import test_backends as smoke
import test_production_deployment as deployment


SOURCES = (
    "MiPlay/Domain/Runtime/WineVersionModels.swift",
    "MiPlay/Infrastructure/Wine/WineGameEnvironmentStorage.swift",
    *deployment.SOURCES[:-1],
    "Tools/Graphics/isolated_environment_fixture.swift",
)
SCOPE = "production private filesystem publication + graphics deployment, concurrent synthetic D3D11; LSFG disabled"


def tree_inventory(root):
    """Hash regular files and link text without following host-drive mappings."""
    inventory = {}
    for directory, folders, files in os.walk(root, followlinks=False):
        for name in folders + files:
            path = Path(directory) / name
            key = str(path.relative_to(root))
            if path.is_symlink():
                inventory[key] = {"link": os.readlink(path)}
            elif path.is_file():
                inventory[key] = {"sha256": smoke.sha256(path), "mode": path.stat().st_mode & 0o777}
    return inventory


def frame_count(path):
    matches = re.findall(r"FIXTURE_SOURCE frame=(\d+)", path.read_text(errors="replace"))
    return int(matches[-1]) + 1 if matches else 0


def expected_mapping(backend, mappings, description):
    # Foundation may render the /tmp alias while lsof reports /private/tmp.
    # Compare physical identities without weakening the owned-root check.
    runtime = Path(description["runtime"]).resolve()
    component = Path(description["componentDirectory"]).resolve()
    mappings = {str(Path(path).resolve()) for path in mappings}
    dxmt = str(runtime / "lib/wine/x86_64-unix/winemetal.so") in mappings
    apple_bridge = str(component / "external/libd3dshared.dylib") in mappings
    apple_framework = any(str(component / "external/D3DMetal.framework") in path for path in mappings)
    return (apple_bridge and apple_framework and not dxmt) if backend == "gptk" else (
        dxmt and not any("D3DMetal.framework/" in path or "libd3dshared.dylib" in path for path in mappings))


class Controller:
    def __init__(self, helper, root, evidence, dxmt, gptk):
        self.stderr = (evidence / "controller-stderr.log").open("w")
        self.process = subprocess.Popen([str(helper), str(root), evidence.name, str(dxmt), str(gptk)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.stderr, text=True,
            bufsize=1, start_new_session=True)
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.process.stdout, selectors.EVENT_READ)
        self.transcript = evidence / "controller.jsonl"

    def response(self, timeout=120):
        if not self.selector.select(timeout):
            raise RuntimeError("timed out waiting for production filesystem controller")
        line = self.process.stdout.readline()
        if not line:
            raise RuntimeError("production controller exited; see controller-stderr.log")
        with self.transcript.open("a") as stream:
            stream.write(line)
        return json.loads(line)

    def call(self, command):
        if self.process.poll() is not None:
            raise RuntimeError("production controller is no longer running")
        self.process.stdin.write(command + "\n")
        self.process.stdin.flush()
        return self.response()

    def close(self):
        self.selector.close()
        if self.process.poll() is None:
            self.process.stdin.close()
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                os.killpg(self.process.pid, signal.SIGTERM)
                self.process.wait(timeout=5)
        self.stderr.close()


def registry_isolation(descriptions, environments, root, evidence):
    key = r"HKCU\Software\MiPlaySyntheticIsolation"
    results = {}
    for backend in ("dxmt", "gptk"):
        runtime = Path(descriptions[backend]["runtime"])
        result = smoke.run_owned([runtime / "bin/wine", "reg", "add", key,
            "/v", "Owner", "/t", "REG_SZ", "/d", backend, "/f"], env=environments[backend],
            root=root, log=evidence / f"registry-{backend}-write.log", timeout=45)
        if result["exit"]:
            raise RuntimeError(f"could not write private {backend} registry marker")
    for backend in ("dxmt", "gptk"):
        runtime = Path(descriptions[backend]["runtime"])
        result = smoke.run_owned([runtime / "bin/wine", "reg", "query", key, "/v", "Owner"],
            env=environments[backend], root=root, log=evidence / f"registry-{backend}-read.log", timeout=30)
        output = Path(result["log"]).read_text(errors="replace")
        results[backend] = result["exit"] == 0 and re.search(r"Owner\s+REG_SZ\s+" + backend + r"\b", output) is not None
    if not all(results.values()):
        raise RuntimeError("per-environment Wine registry values crossed or could not be read")
    return results


def terminate_owned(process):
    if process.poll() is None:
        os.killpg(process.pid, signal.SIGTERM)
        try:
            process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait(timeout=3)


def drain_environment(runtime, prefix, environment, root):
    """Drain one owned server and any detached loader from that exact runtime."""
    smoke.require_owned(runtime, root)
    runtime = runtime.resolve()
    result = smoke.stop_server(runtime, prefix, environment, root)

    def remaining_loaders():
        found = set()
        output = subprocess.check_output(["/bin/ps", "-axo", "pid=,comm="], text=True, timeout=5)
        for line in output.splitlines():
            fields = line.strip().split(None, 1)
            if len(fields) == 2 and fields[1].startswith("/"):
                executable = Path(fields[1]).resolve()
                if executable.is_relative_to(runtime):
                    found.add(int(fields[0]))
        return found

    # A failed Wine GUI initialization can leave a detached loader outside the
    # original process group after its server exits. Exact canonical executable
    # ownership excludes every source runtime and real game process.
    orphans = remaining_loaders()
    result["detached_owned_loaders"] = sorted(orphans)
    for pid in orphans:
        if pid in remaining_loaders():
            try:
                os.kill(pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
    deadline = time.monotonic() + 3
    while remaining_loaders() and time.monotonic() < deadline:
        time.sleep(0.1)
    for pid in remaining_loaders():
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    if remaining_loaders():
        time.sleep(0.2)
    if remaining_loaders():
        raise RuntimeError("detached private Wine loaders did not exit; do not restore their runtime")
    return result


def run_round(stopped, descriptions, environments, controller, root, evidence, baseline, frames):
    survivor = "gptk" if stopped == "dxmt" else "dxmt"
    report = {"stopped_backend": stopped, "surviving_backend": survivor, "passed": False}
    processes, streams, logs = {}, {}, {}
    mappings = {backend: set() for backend in descriptions}
    try:
        for backend, description in descriptions.items():
            stage = controller.call(f"stage {backend}")
            environments[backend].update(stage["environment"])
            log = evidence / f"stop-{stopped}-{backend}.log"
            logs[backend] = log
            streams[backend] = log.open("wb")
            processes[backend] = subprocess.Popen([str(Path(description["runtime"]) / "bin/wine"),
                str(root / "d3d11_present_fixture.exe"), str(frames), "30", "foreground"],
                env=environments[backend], cwd=root, stdout=streams[backend], stderr=subprocess.STDOUT,
                start_new_session=True)
        deadline = time.monotonic() + 45
        while True:
            for backend, process in processes.items():
                if process.poll() is not None:
                    raise RuntimeError(f"{backend} fixture ended before concurrent renderer verification")
                mappings[backend].update(smoke.graphics_mappings(process.pid, root))
            if all(frame_count(logs[b]) >= 30 and expected_mapping(b, mappings[b], descriptions[b]) for b in descriptions):
                break
            if time.monotonic() > deadline:
                raise RuntimeError("both independent renderers were not observed concurrently")
            time.sleep(0.2)
        report["both_alive_with_correct_renderers"] = True
        report["frames_at_overlap"] = {b: frame_count(logs[b]) for b in descriptions}
        survivor_paths = descriptions[survivor]
        before_survivor = deployment.snapshot(Path(survivor_paths["runtime"]), Path(survivor_paths["prefix"]))
        survivor_journal = Path(survivor_paths["prefix"]) / ".miplay-graphics-deployment/journal.json"
        journal_hash = smoke.sha256(survivor_journal)
        stop_paths = descriptions[stopped]
        report["selected_server_cleanup"] = drain_environment(Path(stop_paths["runtime"]),
            Path(stop_paths["prefix"]), environments[stopped], root)
        processes[stopped].wait(timeout=10)
        controller.call(f"recover {stopped}")
        report["stopped_environment_restored"] = deployment.snapshot(Path(stop_paths["runtime"]),
            Path(stop_paths["prefix"])) == baseline[stopped]
        report["survivor_modules_unchanged"] = deployment.snapshot(Path(survivor_paths["runtime"]),
            Path(survivor_paths["prefix"])) == before_survivor
        report["survivor_journal_unchanged"] = smoke.sha256(survivor_journal) == journal_hash
        after_cleanup = frame_count(logs[survivor])
        report["survivor_frames_at_cleanup"] = after_cleanup
        deadline = time.monotonic() + 20
        while frame_count(logs[survivor]) < after_cleanup + 60:
            if processes[survivor].poll() is not None:
                raise RuntimeError("other renderer stopped before rendering 60 further frames")
            if time.monotonic() > deadline:
                raise RuntimeError("other renderer stopped advancing after selected-server cleanup")
            time.sleep(0.2)
        report["survivor_advanced_after_other_recovery"] = True
        processes[survivor].wait(timeout=60)
        output = logs[survivor].read_text(errors="replace")
        done = re.findall(r"FIXTURE_DONE presented=(\d+)", output)
        report["survivor_completed_frames"] = int(done[-1]) if done else 0
        report["survivor_exit"] = processes[survivor].returncode
        report["passed"] = all(report[key] for key in ("stopped_environment_restored", "survivor_modules_unchanged",
            "survivor_journal_unchanged", "survivor_advanced_after_other_recovery"))
        report["passed"] &= report["survivor_exit"] == 0 and report["survivor_completed_frames"] == frames
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        report["error"] = str(error)
    finally:
        cleanup = {}
        for backend, process in processes.items():
            try:
                description = descriptions[backend]
                drain_environment(Path(description["runtime"]), Path(description["prefix"]), environments[backend], root)
                terminate_owned(process)
                controller.call(f"recover {backend}")
                cleanup[backend] = deployment.snapshot(Path(description["runtime"]), Path(description["prefix"])) == baseline[backend]
            except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
                cleanup[backend] = str(error)
            streams[backend].close()
        report["cleanup_restored_baselines"] = cleanup
        report["mapped_graphics_modules"] = {b: sorted(paths) for b, paths in mappings.items()}
        report["passed"] &= len(cleanup) == 2 and all(value is True for value in cleanup.values())
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, required=True, help="completed, marked test_backends.py output root")
    parser.add_argument("--dxmt", type=Path, default=smoke.APP / "RuntimeAssets/dxmt")
    parser.add_argument("--gptk", type=Path, help="defaults to the existing private GPTK copy")
    parser.add_argument("--evidence-name", default="isolated-environments")
    parser.add_argument("--frames", type=int, default=600)
    args = parser.parse_args()
    root = args.root.expanduser().resolve()
    if not root.is_relative_to(Path("/tmp").resolve()) or root == Path("/tmp").resolve():
        parser.error("root must be a dedicated directory below /tmp")
    marker = root / smoke.MARKER
    if marker.is_symlink() or marker.read_text() != "Owned synthetic graphics test only.\n":
        parser.error("missing exact synthetic-test ownership marker")
    if not re.fullmatch(r"isolated-environments[a-zA-Z0-9_-]*", args.evidence_name):
        parser.error("evidence name must be a simple isolated-environments-prefixed directory name")
    if not 600 <= args.frames <= 1800:
        parser.error("frames must be 600..1800 so the surviving renderer has time to continue")
    evidence = root / args.evidence_name
    if evidence.exists():
        parser.error("evidence already exists; choose a new name and preserve prior results")
    for path in (root / "runtime", root / "prefix", root / "d3d11_present_fixture.exe"):
        smoke.require_owned(path, root)
    if (root / "prefix/.miplay-graphics-deployment").exists():
        parser.error("recover the private seed's existing graphics transaction first")
    evidence.mkdir()
    dxmt = args.dxmt.expanduser().resolve()
    gptk = args.gptk.expanduser().resolve() if args.gptk else root / "gptk"
    hashes = {name: smoke.sha256(smoke.APP / name) for name in SOURCES}
    # Only the surrounding error wrapper and fixed identity are supplied here;
    # storage, copying, path checks, publication and deployment are production.
    manager = smoke.APP / "MiPlay/Domain/Runtime/WineVersionManager.swift"
    catalog = smoke.APP / "MiPlay/Domain/Runtime/BuiltInWineVersions.swift"
    tag = re.search(r'fixedTag\s*=\s*"([a-zA-Z0-9._-]+)"', catalog.read_text())
    if not tag or not re.search(r'fixedRuntimeTag\s*=\s*BuiltInWineVersions.fixedTag\b', manager.read_text()):
        raise RuntimeError("cannot extract production fixed runtime identity")
    scaffolding = evidence / "compilation_scaffolding.swift"
    scaffolding.write_text('import Foundation\n'
        f'enum WineVersionManager {{ static let fixedRuntimeTag = "{tag.group(1)}" }}\n'
        'enum WineRuntimeProvider { enum WineError: Error, LocalizedError { case recoveryRequired(String); '
        'var errorDescription: String? { switch self { case .recoveryRequired(let reason): return reason } } } }\n')
    helper = evidence / "isolated_environment_fixture"
    compiled = subprocess.run(["/usr/bin/xcrun", "swiftc", "-parse-as-library", "-swift-version", "5", "-O",
        *[str(smoke.APP / path) for path in SOURCES], str(scaffolding), "-o", str(helper)],
        capture_output=True, text=True, timeout=120)
    (evidence / "compile.log").write_text(compiled.stdout + compiled.stderr)
    if compiled.returncode:
        raise RuntimeError(f"Swift helper compilation failed; see {evidence / 'compile.log'}")
    if hashes != {name: smoke.sha256(smoke.APP / name) for name in SOURCES}:
        raise RuntimeError("production sources changed during compilation")
    seed_before = {name: tree_inventory(root / name) for name in ("runtime", "prefix")}
    report = {"scope": SCOPE, "production_source_sha256": hashes, "compiled_helper_sha256": smoke.sha256(helper),
        "root": str(root), "rounds": [], "passed": False}
    controller = None
    environments = {}
    clean = {key: value for key, value in os.environ.items() if not
        (key.startswith(("WINE", "CX_", "DYLD_", "LSFGM_", "MIPLAY_", "D3DM", "DXMT_", "DXVK_", "MTL_", "METAL_", "VK_"))
         or key == "DISABLE_LSFGM")}
    try:
        controller = Controller(helper, root, evidence, dxmt, gptk)
        ready = controller.response()
        if ready.get("event") != "ready":
            raise RuntimeError("production builder did not publish both environments")
        descriptions = ready["environments"]
        report["environments"] = descriptions
        baseline = {}
        for backend, description in descriptions.items():
            runtime, prefix = Path(description["runtime"]), Path(description["prefix"])
            for path in (runtime, prefix):
                smoke.require_owned(path, root)
            baseline[backend] = deployment.snapshot(runtime, prefix)
            env = dict(clean, WINEPREFIX=str(prefix), WINEARCH="win64", WINEDLLOVERRIDES="winemenubuilder.exe=d",
                WINEDEBUG="fixme-all,err-unwind,+loaddll", LANG="zh_CN.UTF-8", LC_ALL="zh_CN.UTF-8",
                LC_CTYPE="zh_CN.UTF-8", LC_MESSAGES="zh_CN.UTF-8", LANGUAGE="zh_CN:zh",
                MIPLAY_FIXTURE_WIDTH="640", MIPLAY_FIXTURE_HEIGHT="360")
            for key, name in (("XDG_CACHE_HOME", "cache"), ("XDG_CONFIG_HOME", "config"), ("TMPDIR", "temp")):
                # Wine's private server is selected by prefix identity. Keep
                # its Unix IPC root short, as in the existing backend fixture;
                # nesting TMPDIR under the evidence/backend path can exceed
                # Darwin's Unix-socket path capacity.
                directory = root / "temp" if key == "TMPDIR" else evidence / backend / name
                directory.mkdir(parents=True, exist_ok=True)
                env[key] = str(directory) + ("/" if key == "TMPDIR" else "")
            environments[backend] = env
        report["distinct_regular_file_inodes"] = all(len({
            (Path(descriptions[b][area]) / relative).stat().st_ino for b in descriptions}) == 2
            and all((Path(descriptions[b][area]) / relative).stat().st_ino != (root / area / relative).stat().st_ino
                    for b in descriptions)
            for area, relative in (("runtime", "bin/wine"), ("prefix", "user.reg")))
        if not report["distinct_regular_file_inodes"]:
            raise RuntimeError("private regular files unexpectedly share source/peer inodes")
        report["registry_isolation"] = registry_isolation(descriptions, environments, root, evidence)
        # Registry probes can leave Wine's explorer/device processes running.
        # Finish that initialization session before replacing any renderer.
        report["registry_probe_cleanup"] = {backend: drain_environment(Path(description["runtime"]),
            Path(description["prefix"]), environments[backend], root)
            for backend, description in descriptions.items()}
        for stopped in ("dxmt", "gptk"):
            result = run_round(stopped, descriptions, environments, controller, root, evidence, baseline, args.frames)
            report["rounds"].append(result)
            (evidence / "results.json").write_text(json.dumps(report, indent=2) + "\n")
            print(f"stop {stopped}, keep peer rendering: {'PASS' if result['passed'] else 'FAIL'}", flush=True)
            if not result["passed"]:
                break
        controller.call("quit")
        controller.process.wait(timeout=5)
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        report["error"] = str(error)
    finally:
        # If preparation/registry setup failed before a round, still drain only
        # paths published by this controller before attempting recovery.
        if controller is not None:
            for backend, description in report.get("environments", {}).items():
                try:
                    drain_environment(Path(description["runtime"]), Path(description["prefix"]),
                        environments.get(backend, dict(clean, WINEPREFIX=description["prefix"])), root)
                    if controller.process.poll() is None:
                        controller.call(f"recover {backend}")
                except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
                    report.setdefault("cleanup_errors", []).append(str(error))
            controller.close()
        report["seed_runtime_unchanged"] = tree_inventory(root / "runtime") == seed_before["runtime"]
        report["seed_prefix_unchanged"] = tree_inventory(root / "prefix") == seed_before["prefix"]
        report["production_sources_unchanged_during_test"] = hashes == {name: smoke.sha256(smoke.APP / name) for name in SOURCES}
        report["passed"] = (not report.get("error") and not report.get("cleanup_errors")
            and len(report["rounds"]) == 2 and all(result["passed"] for result in report["rounds"])
            and report["seed_runtime_unchanged"] and report["seed_prefix_unchanged"]
            and report["production_sources_unchanged_during_test"])
        (evidence / "results.json").write_text(json.dumps(report, indent=2) + "\n")
        print(f"Evidence: {evidence / 'results.json'}", flush=True)
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        print(f"Isolated environment smoke failed: {error}", file=sys.stderr)
        sys.exit(1)
