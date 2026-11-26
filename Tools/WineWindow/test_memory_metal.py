#!/usr/bin/env python3
"""Run real native Metal evidence; never runs Wine/games or global pressure tools."""
from pathlib import Path
import argparse
import datetime as dt
import hashlib
import json
import math
import os
import platform
import shutil
import subprocess
import sys
import tempfile
import time
import uuid


def percentile(values, fraction):
    ordered = sorted(values)
    return ordered[max(0, math.ceil(len(ordered) * fraction) - 1)] if ordered else None


def distribution(values):
    return {"count": len(values), "p95_ms": percentile(values, .95), "p99_ms": percentile(values, .99),
            "max_ms": max(values) if values else None,
            "over_50ms": sum(value > 50 for value in values), "over_100ms": sum(value > 100 for value in values)}


def frame_window(raw, start, end):
    # Actual presentation intervals; keep only pairs submitted within the window.
    frames = sorted((frame for frame in raw["frames"] if math.isfinite(frame["presented_time"]) and frame["presented_time"] > 0),
                    key=lambda frame: frame["presented_time"])
    intervals = [(right["presented_time"] - left["presented_time"]) * 1000
                 for left, right in zip(frames, frames[1:])
                 if left["submitted_elapsed_seconds"] >= start and right["submitted_elapsed_seconds"] <= end]
    hooks = [frame["observe_call_ns"] / 1000 for frame in frames if start <= frame["submitted_elapsed_seconds"] <= end]
    return {"start_seconds": start, "end_seconds": end, "presentation_intervals": distribution(intervals),
            "observe_call_us": {"count": len(hooks), "p95": percentile(hooks, .95), "p99": percentile(hooks, .99),
                                "max": max(hooks) if hooks else None}}


def read_events(directory):
    events = []
    for name in ("events.1.jsonl", "events.jsonl"):
        path = directory / name
        if path.exists():
            for line in path.read_text().splitlines():
                try:
                    events.append(json.loads(line))
                except json.JSONDecodeError:
                    pass  # A producer may be appending its final line.
    return events


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", type=Path, help="New evidence directory; defaults to a private /tmp directory")
    parser.add_argument("--automatic-startup", action="store_true",
                        help="Only verify 16s of actual auto-enabled Metal startup, without malloc stress or relief")
    args = parser.parse_args()
    tools = Path(__file__).resolve().parent
    if args.output:
        output = args.output.resolve()
        output.mkdir(mode=0o700, parents=True, exist_ok=False)
    else:
        output = Path(tempfile.mkdtemp(prefix="miplay-memory-metal-", dir="/private/tmp"))
    os.chmod(output, 0o700)
    source = output / "source"
    source.mkdir(mode=0o700)
    for name in ("memory_metal_fixture.m", "miplay_memory.h"):
        shutil.copy2(tools / name, source / name)
    binary = output / "MemoryMetalFixture"
    subprocess.run(["clang", "-arch", "x86_64", "-O2", "-fblocks", "-Wall", "-Wextra", "-Werror",
                    str(source / "memory_metal_fixture.m"), "-framework", "AppKit", "-framework", "Metal",
                    "-framework", "QuartzCore", "-o", str(binary)], check=True)
    build = {"header_sha256": hashlib.sha256((source / "miplay_memory.h").read_bytes()).hexdigest(),
             "fixture_sha256": hashlib.sha256((source / "memory_metal_fixture.m").read_bytes()).hexdigest(),
             "binary_sha256": hashlib.sha256(binary.read_bytes()).hexdigest()}
    (output / "build.json").write_text(json.dumps(build, indent=2) + "\n")
    results = {}
    print(f"Evidence: {output}", flush=True)
    cases = (("automatic", 16),) if args.automatic_startup else (("baseline", 16), ("observe", 16), ("relief", 67))
    for mode, duration in cases:
        case = output / mode
        case.mkdir(mode=0o700)
        env = {key: value for key, value in os.environ.items() if not key.startswith("MIPLAY_MEMORY_")}
        session = str(uuid.uuid4()).upper()  # Swift UUID.uuidString spelling.
        directory = case
        cli = None
        if mode == "relief":
            cli_root = case / "cli-root"
            cli_root.mkdir(mode=0o700)
            game_directory = cli_root / "ZenlessZoneZero"
            game_directory.mkdir(mode=0o700)
            directory = game_directory / session
            directory.mkdir(mode=0o700)
            launch = {"schemaVersion": 1, "sessionID": session, "gameID": "ZenlessZoneZero",
                      "graphicsBackend": "gptk", "useDirectX12": True,
                      "createdAt": dt.datetime.now(dt.timezone.utc).isoformat()}
            fd = os.open(directory / "launch.json", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "w") as stream:
                json.dump(launch, stream)
            cli = [sys.executable, str(tools.parent / "GameMemory" / "diagnose.py"), "--root", str(cli_root)]
        if mode != "baseline":
            env.update(MIPLAY_MEMORY_DIRECTORY=str(directory), MIPLAY_MEMORY_SESSION=session,
                       MIPLAY_MEMORY_GAME_ID="ZenlessZoneZero", MIPLAY_MEMORY_BACKEND="gptk", MIPLAY_MEMORY_DX12="1",
                       MIPLAY_MEMORY_AUTOMATIC="1" if mode == "automatic" else "0")
        process = subprocess.Popen([str(binary), mode, str(directory), str(duration)], env=env)
        began = time.monotonic()
        requested = False
        reported = False
        while process.poll() is None:
            if mode == "relief" and not requested and time.monotonic() - began >= 32:
                response = subprocess.run([*cli, "relief", "--session", session.lower()],
                                          capture_output=True, text=True, timeout=5)
                (case / "cli-relief.txt").write_text(response.stdout + response.stderr)
                assert response.returncode == 0, f"Live CLI relief failed: {response.stdout}{response.stderr}"
                requested = True
            if mode == "relief" and not reported and time.monotonic() - began >= 65:
                response = subprocess.run([*cli, "report", "--session", session.lower()],
                                          capture_output=True, text=True, timeout=5)
                (case / "cli-report.txt").write_text(response.stdout + response.stderr)
                assert response.returncode == 0 and "Monitor: active" in response.stdout, "Live CLI report did not verify actual lock/PID/start identity"
                assert "Relief #1:" in response.stdout, "Live CLI report did not read completed native relief evidence"
                reported = True
            if time.monotonic() - began > duration + 15:
                process.kill()
                raise RuntimeError(f"{mode} isolated fixture timed out")
            time.sleep(.1)
        if process.returncode:
            raise RuntimeError(f"{mode} isolated fixture exited {process.returncode}")
        raw = json.loads((directory / "metal-raw.json").read_text())
        events = read_events(directory)
        result = {"all_steady": frame_window(raw, 1, duration - 1), "early_5s": frame_window(raw, 1, 6),
                  "late_5s": frame_window(raw, duration - 6, duration - 1), "malloc_stress": raw["malloc_stress"],
                  "memory_samples": raw["memory_samples"], "event_types": [event["type"] for event in events],
                  "submitted": raw["submitted"], "completed": raw["completed"],
                  "invalid_presented_time": sum(not math.isfinite(frame["presented_time"]) or frame["presented_time"] <= 0
                                                for frame in raw["frames"])}
        assert raw["completed"] > 300
        if mode == "automatic":
            assert not raw["malloc_stress"], "Automatic startup contract must not allocate the stress workload"
            assert not any(event["type"] in ("relief_started", "relief_result") for event in events), "Automatic relief ran inside its 60s warmup"
            status = json.loads((directory / "status.json").read_text())
            starts = [event for event in events if event["type"] == "start"]
            samples = [event for event in events if event["type"] == "sample"]
            assert status["pid"] == raw["pid"] and status["automatic_relief"] is True
            assert len(starts) == 1 and starts[0]["automatic_relief"] is True
            assert len(samples) >= 2, "Auto-enabled native monitor did not keep sampling"
            assert all(sample["auto_policy"]["enabled"] is True and
                       sample["auto_policy"]["suspended"] is False and
                       sample["auto_policy"]["reason"] == "warmup" for sample in samples)
            result["startup_contract"] = {"automatic_env": "1", "native_status_enabled": True,
                                          "native_start_enabled": True, "sample_count": len(samples),
                                          "all_samples_in_warmup": True, "relief_event_count": 0,
                                          "extra_malloc_workload": False}
        else:
            assert raw["malloc_stress"]["allocated_bytes"] == 128 * 1024 * 1024
        assert raw["completed"] - result["invalid_presented_time"] > 300, "Too few actually presented Metal frames; drawable completion alone is insufficient"
        assert result["early_5s"]["presentation_intervals"]["count"] > 100
        assert result["late_5s"]["presentation_intervals"]["count"] > 100
        if mode == "baseline":
            assert not events and not (directory / "status.json").exists(), "Unset env must remain inert"
        else:
            assert any(event["type"] == "sample" for event in events), "Production sampling did not start"
        if mode == "relief":
            started = next(event for event in events if event["type"] == "relief_started")
            relief = next(event for event in events if event["type"] == "relief_result")
            instant = (started["unix_ns"] - raw["unix_started_ns"]) / 1e9
            result.update(relief=relief, pre_relief_10s=frame_window(raw, instant - 10, instant),
                          post_relief_10s=frame_window(raw, instant, instant + 10))
            assert relief["goal_bytes"] == 64 * 1024 * 1024
            assert relief["before"]["frames"]["count"] and relief["after"]["frames"]["count"]
            assert requested and reported
            result["cli_e2e"] = {"session_directory": str(directory), "selector": session.lower(),
                                 "live_relief_succeeded": requested, "live_report_verified_identity_and_result": reported}
        results[mode] = result
        print(f"{mode}: {json.dumps(result['all_steady'], sort_keys=True)}", flush=True)
    evidence = {"version": 1, "platform": platform.platform(), "architecture": "x86_64 (matches Wine driver)",
                "contract_only": args.automatic_startup,
                **build, "cases": results,
                "limits": ["Small isolated 60 Hz Metal clear workload; cannot establish game performance or absence of stutter.",
                           "observe_call_us measures acquisition-side registration only; asynchronous callback execution is excluded.",
                           "Runs sequentially on a live desktop; system activity and refresh timing can affect frame tails."]}
    if args.automatic_startup:
        evidence["limits"].append("Only verifies real auto-enabled startup and warmup gating; it does not trigger allocator relief or evaluate automatic-policy performance.")
    (output / "summary.json").write_text(json.dumps(evidence, indent=2) + "\n")
    print(f"Summary: {output / 'summary.json'}", flush=True)


if __name__ == "__main__":
    main()
