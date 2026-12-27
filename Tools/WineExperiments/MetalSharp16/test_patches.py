#!/usr/bin/env python3
"""Exercise pinned Wine functions with local fakes. Never run a Wine loader."""
import argparse
from pathlib import Path
import re
import subprocess
import tempfile


HERE = Path(__file__).resolve().parent
REVISION = "00e93fb8c0536e968f4edb462bc8892fcf0d4d9e"
PATCHES = [HERE.parent.parent / "WineDualSense/metalsharp-16-native-dualsense.patch",
           HERE.parent.parent / "WineWindow/metalsharp-zf-browser.patch",
           HERE / "metalsharp-shm-flush.patch", HERE / "threadpool-idle-timer.patch"]


def function(source, name):
    start = re.search(r"^\w[\w *]+\b" + name + r"\([^;{}]*\)\n\{", source, re.MULTILINE)
    if not start:
        raise ValueError(f"Missing {name}")
    return source[start.start():source.index("\n}", start.end()) + 2] + "\n"


def write_fixture_headers(work):
    def source(name):
        return (work / "dlls" / name).read_text()

    system = source("win32u/sysparams.c")
    drawing = source("win32u/dce.c")
    threadpool = source("ntdll/threadpool.c")
    browser = source("kernelbase/launchers.c")
    locks = ["user_lock", "user_unlock", "user_check_not_lock"]
    if "BOOL user_lock_owned(void)" in system:
        locks.insert(2, "user_lock_owned")
    (work / "surfaces.inc").write_text(
        "".join(function(system, name) for name in locks)
        + "".join(function(drawing, name) for name in ("shm_surface_flush", "window_surface_flush")))
    (work / "timers.inc").write_text(function(threadpool, "get_next_timeout") + function(threadpool, "update_timers"))
    (work / "browser.inc").write_text(
        browser[browser.index("struct launcher_process_policy\n"):browser.index("static BOOL is_chromium_browser")]
        + function(browser, "get_launcher_process_args"))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="Local MetalSharp-Wine src/wine Git repository")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="miplay-compat-") as folder:
        work = Path(folder)
        # Use committed inputs even if the developer's tree has other patches.
        inputs = {"include/wine/list.h"}
        for patch in PATCHES:
            inputs.update(re.findall(r"^--- a/(\S+)", patch.read_text(), re.M))
        for name in sorted(inputs):
            if Path(name).is_absolute() or ".." in Path(name).parts:
                raise ValueError(f"Invalid patch path {name}")
            target = work / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(subprocess.check_output(
                ["git", "--no-replace-objects", "-C", args.source, "show", f"{REVISION}:{name}"]))
        for phase in ("stock", "patched"):
            if phase == "patched":
                subprocess.run(["git", "apply", "--no-index", *PATCHES], cwd=work, check=True)
                print("DualSense, ZFGameBrowser, shared surface and timer patches apply together", flush=True)
            write_fixture_headers(work)
            binary = work / phase
            subprocess.run(["clang", "-std=c11", "-Wall", "-Werror", "-O1", "-pthread",
                            "-fsanitize=undefined", "-fno-sanitize-recover=all",
                            "-I", work, "-I", work / "include", "-DPATCHED=" + str(int(phase == "patched")),
                            HERE / "compat_fixture.c", "-o", binary], cwd=work, check=True)
            subprocess.run([binary], cwd=work, timeout=10, check=True)


if __name__ == "__main__":
    main()
