#!/usr/bin/env python3
"""Verify the exact marker hook extracted from the Wine patch; never runs Wine or changes networking."""
from pathlib import Path
import argparse
import subprocess
import tempfile


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--real-presentation", action="store_true", help="Also briefly display an isolated native Metal window")
    args = parser.parse_args()
    tools = Path(__file__).resolve().parent
    additions = "\n".join(line[1:] for line in (tools / "first-presented-frame.patch").read_text().splitlines()
                          if line.startswith("+") and not line.startswith("+++"))
    hook = additions[additions.index("/* All renderer backends"):additions.index("        id<CAMetalDrawable> drawable = [super nextDrawable];")]
    with tempfile.TemporaryDirectory(prefix="MiPlay-First-Frame-") as temporary:
        root = Path(temporary)
        (root / "first_frame_hook.inc").write_text(hook)
        binary = root / "FirstFrameFixture"
        subprocess.run(["clang", "-fblocks", "-Wall", "-Wextra", "-Werror", "-I", str(root),
                        str(tools / "first_frame_fixture.m"), "-framework", "AppKit", "-framework", "Metal",
                        "-framework", "QuartzCore", "-o", str(binary)], check=True)
        scenarios = ["gating", "once", "existing", "retry"]
        if args.real_presentation:
            scenarios.append("real")
        for scenario in scenarios:
            directory = root / scenario
            if scenario != "retry":
                directory.mkdir()
            subprocess.run([str(binary), scenario, str(directory / "first-frame")], check=True, timeout=8)
            print(f"{scenario}: passed")


if __name__ == "__main__":
    main()
