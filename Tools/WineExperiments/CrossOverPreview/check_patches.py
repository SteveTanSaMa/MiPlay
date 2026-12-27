"""Test the shared surface and timer changes without starting Wine."""
from pathlib import Path
import subprocess
import sys
import tempfile

shared = Path(__file__).resolve().parent.parent / "MetalSharp16"
sys.path.insert(0, str(shared))
from test_patches import function


def check(source, patched):
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        system = (source / "dlls/win32u/sysparams.c").read_text()
        drawing = (source / "dlls/win32u/dce.c").read_text()
        timers = (source / "dlls/ntdll/threadpool.c").read_text()
        locks = ["user_lock", "user_unlock", "user_check_not_lock"]
        if patched:
            locks.insert(2, "user_lock_owned")
        (work / "surfaces.inc").write_text(
            "".join(function(system, name) for name in locks)
            + function(drawing, "shm_surface_flush") + function(drawing, "window_surface_flush"))
        (work / "timers.inc").write_text(function(timers, "get_next_timeout") + function(timers, "update_timers"))
        fixture = (shared / "compat_fixture.c").read_text().split("typedef wchar_t WCHAR;")[0]
        (work / "check.c").write_text(fixture + "int main(void) { test_surface(); test_timers(); return 0; }")
        subprocess.run(["/usr/bin/clang", "-std=c11", "-Wall", "-Werror", "-O1", "-pthread",
                        "-fsanitize=undefined", "-fno-sanitize-recover=all", "-I", work,
                        "-I", source / "include", f"-DPATCHED={int(patched)}", "check.c",
                        "-o", "check"], cwd=work, check=True)
        subprocess.run([work / "check"], timeout=10, cwd=work, check=True)
        print("Surface and timer checks passed", "patched" if patched else "stock")


if __name__ == "__main__":
    check(Path(sys.argv[1]).resolve(), "--stock" not in sys.argv)
