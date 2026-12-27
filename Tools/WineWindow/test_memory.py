#!/usr/bin/env python3
"""Native diagnostics tests: fake allocator/clock, real TASK_VM_INFO, no Wine or games."""
from pathlib import Path
import argparse
import json
import os
import subprocess
import tempfile


def run_suite(binary, root):
    scenarios = ["gate_missing", "gate_relative", "gate_permissions", "gate_symlink", "gate_metadata",
                 "observe_layer", "memory", "frames", "normal", "rotation", "write_failure", "fork",
                 "no_frames", "unsafe_requests", "no_benefit", "benefit", "spike", "uppercase"]
    scenarios += ["auto_off", "auto_invalid_env", "auto_warmup", "auto_normal", "auto_growth", "auto_growth_reset",
                  "auto_critical", "auto_no_frames", "auto_paused", "auto_dead_layer", "auto_missing_memory",
                  "auto_manual", "auto_backoff", "auto_benefit_reset", "auto_spike", "auto_slow", "auto_inconclusive"]
    for scenario in scenarios:
        directory = root / scenario
        directory.mkdir(mode=0o700)
        target = directory
        if scenario == "gate_permissions":
            directory.chmod(0o755)
        elif scenario == "gate_symlink":
            target = root / "linked-directory"
            target.symlink_to(directory, target_is_directory=True)
        environment = os.environ.copy()
        environment["ASAN_OPTIONS"] = "detect_leaks=0:halt_on_error=1"
        environment["UBSAN_OPTIONS"] = "halt_on_error=1:print_stacktrace=1"
        subprocess.run([str(binary), scenario, str(target)], check=True, timeout=20, env=environment)
        if scenario.startswith("gate_"):
            assert not list(directory.iterdir()), f"{scenario} wrote diagnostics despite failing opt-in"
        else:
            for log in directory.glob("events*.jsonl"):
                if log.is_symlink():
                    continue
                assert log.stat().st_size <= 512 * 1024
                assert log.stat().st_mode & 0o777 == 0o600
                for line in log.read_text().splitlines():
                    event = json.loads(line)
                    if event["type"] == "start":
                        assert event["page_size"] in (4096, 16384)
                    assert event["pid"] > 0 and event["session"].lower() == "a38b4bd5-52c4-41f9-a253-a9f00ba679bc"
                    assert "MIPLAY_MEMORY_DIRECTORY" not in line and str(directory) not in line
        print(f"{binary.name}: {scenario}: passed", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sanitizers", action="store_true", help="Also run AddressSanitizer + UndefinedBehaviorSanitizer")
    args = parser.parse_args()
    tools = Path(__file__).resolve().parent
    with tempfile.TemporaryDirectory(prefix="MiPlay-Memory-") as temporary:
        root = Path(temporary)
        for sanitized in ([False, True] if args.sanitizers else [False]):
            binary = root / ("MemoryFixtureSanitized" if sanitized else "MemoryFixture")
            command = ["clang", "-fblocks", "-fno-objc-arc", "-Wall", "-Wextra", "-Werror", "-g",
                       str(tools / "memory_fixture.m"), "-framework", "Foundation", "-framework", "Metal",
                       "-framework", "QuartzCore", "-o", str(binary)]
            if sanitized:
                command += ["-fsanitize=address,undefined", "-fno-omit-frame-pointer"]
            subprocess.run(command, check=True)
            cases = root / (binary.name + "-cases")
            cases.mkdir(mode=0o700)
            run_suite(binary, cases)


if __name__ == "__main__":
    main()
