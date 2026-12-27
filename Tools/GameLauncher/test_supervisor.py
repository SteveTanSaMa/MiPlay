#!/usr/bin/env python3
"""Exercise the real native helper with isolated loader/server test doubles.

Run on macOS: python3 Tools/GameLauncher/test_supervisor.py
This test never starts Wine, reads a game directory, or signals a user process.
"""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time


def main():
    source = Path(__file__).resolve().parent
    with tempfile.TemporaryDirectory(prefix="miplay-supervisor-") as temporary:
        root = Path(temporary)
        helper = root / "GameLauncher"
        fixture = root / "fixture"
        for input_file, output_file in (("GameLauncher.c", helper), ("supervisor_fixture.c", fixture)):
            subprocess.run(["xcrun", "clang", "-O2", "-Wall", "-Wextra", "-Werror",
                            str(source / input_file), "-o", str(output_file)], check=True)

        def runtime(name, arm64=False):
            directory = root / name
            layout = "aarch64-unix/wine.app/Contents/MacOS/wine" if arm64 else "x86_64-unix/wine"
            loader = directory / "lib/wine" / layout
            server = directory / "bin/wineserver"
            for target in (loader, server):
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(fixture, target)
            return loader, server

        loader, server = runtime("runtime")
        arm_loader, arm_server = runtime("arm-runtime", arm64=True)
        arm_entry = arm_server.with_name("wine")
        arm_entry.symlink_to(Path("..") / arm_loader.relative_to(arm_server.parent.parent))
        other_loader, _ = runtime("other-runtime")
        named_loaders = []
        for name, original in (("named", loader), ("wrong-named", other_loader)):
            alias = root / name / "Game"
            alias.parent.mkdir()
            os.link(original, alias)
            named_loaders.append(alias)
        image = root / "game/Game.exe"
        other_image = root / "other-game/Game.exe"
        for path in (image, other_image):
            path.parent.mkdir()
            path.write_bytes(b"fixture" * 1024)

        def run(label, code, *, actual_image=image, actual_loader=loader, actual_server=server, named_loader=None, matches=True):
            prefix = root / label
            prefix.mkdir()
            status = prefix / "status"
            environment = {key: value for key, value in os.environ.items()
                           if not key.startswith(("MIPLAY_", "DYLD_", "LSFGM_", "MTL_", "METAL_"))}
            environment.update(WINEPREFIX=str(prefix), MIPLAY_GAME_EXECUTABLE=str(image),
                               MIPLAY_WAIT_WINESERVER=str(actual_server), MIPLAY_LAUNCH_STATUS=str(status))
            if named_loader is not None:
                environment["MIPLAY_TEST_NAMED_LOADER"] = str(named_loader)
            started = time.monotonic()
            process = subprocess.Popen([str(helper), str(actual_loader), "--detach",
                                        str(actual_image), "1.5", str(code)], env=environment)
            try:
                if matches:
                    assert process.wait(timeout=15) == code, label
                    assert status.read_text() == f"exit:{code}\n", label
                    assert (prefix / "stopped").exists(), label
                else:
                    # The false image/loader must not authorize server shutdown.
                    time.sleep(4)
                    assert process.poll() is None, label
                    assert not (prefix / "stopped").exists(), label
                    subprocess.run([str(actual_server), "-k"], env=environment, check=True)
                    assert process.wait(timeout=5) == 0, label
                print(f"PASS {label} ({time.monotonic() - started:.2f}s)", flush=True)
            finally:
                subprocess.run([str(actual_server), "-k"], env=environment, check=True)
                if process.poll() is None:
                    process.kill()
                process.wait()

        run("detached-success", 0)
        run("detached-failure", 7)
        run("named-loader-hardlink", 7, named_loader=named_loaders[0])
        run("wrong-image", 0, actual_image=other_image, matches=False)
        run("wrong-loader", 0, actual_loader=other_loader, matches=False)
        run("wrong-named-loader", 0, named_loader=named_loaders[1], matches=False)
        run("arm64-bundle-alias", 7, actual_loader=arm_entry, actual_server=arm_server)
        # MetalSharp has a separate entry point and a loader alias inside lib/wine.
        arm_loader.parents[3].joinpath("wine").symlink_to("wine.app/Contents/MacOS/wine")
        arm_entry.unlink()
        shutil.copy2(fixture, arm_entry)
        run("arm64-metalsharp", 7, actual_loader=arm_entry, actual_server=arm_server,
            named_loader=arm_loader)

        moltenvk = root / "moltenvk"
        moltenvk.mkdir()
        (moltenvk / "libMoltenVK.dylib").write_bytes(b"fixture")
        for alias in ("libvulkan.dylib", "libvulkan.1.dylib"):
            (moltenvk / alias).symlink_to("libMoltenVK.dylib")
        prefix = root / "renderer-prefix"
        prefix.mkdir()
        (prefix / "stopped").touch()
        renderer = {
            "MIPLAY_VKD3D_LIBRARY_PATH": str(moltenvk),
            "VK_DRIVER_FILES": "/fixture/MoltenVK_icd.json",
            "VK_ICD_FILENAMES": "/fixture/MoltenVK_icd.json",
            "VKD3D_CONFIG_FILE": "Z:/fixture/vkd3d.conf",
            "DXVK_CONFIG_FILE": "Z:/fixture/dxvk.conf",
            "MallocSpaceEfficient": "1",
        }
        launch = {
            **renderer,
            "DYLD_LIBRARY_PATH": "/unused/inherited",
            "MVK_CONFIG_LOG_LEVEL": "inherited",
            "WINEPREFIX": str(prefix),
            "MIPLAY_WAIT_WINESERVER": str(arm_server),
            "MIPLAY_TEST_CHECK_RENDERER_WAITER": "1",
        }
        marker = "MIPLAY_ALLOWED_RUNTIME_VARIABLES"
        launch[marker] = ",".join((*sorted(renderer), "MIPLAY_WAIT_WINESERVER"))
        command = [str(helper), str(arm_entry), "--renderer-env"]
        accepted = subprocess.run(command, env=launch, text=True, capture_output=True, check=True, timeout=5)
        observed = dict(line.split("=", 1) for line in accepted.stdout.splitlines() if "=" in line)
        for key, value in renderer.items():
            assert observed[key] == ("<unset>" if key == "MIPLAY_VKD3D_LIBRARY_PATH" else value), key
        assert observed["DYLD_LIBRARY_PATH"] == str(moltenvk)
        assert observed["MVK_CONFIG_LOG_LEVEL"] == "<unset>"
        assert "renderer-waiter-clean" in accepted.stdout

        # A nested Wine/CrossOver session must not decide this game's loader
        # or page size. The current game's translator still reaches Wine.
        inherited = {"WINELOADERNOEXEC": "1", "WINE_4K_PAGES": "0", "WINE_LINUXHOST": "1",
                     "CX_ALT_LOADER_SOCKET": "/old/socket", "CX_X86_EMULATOR": "fex",
                     "CX_GRAPHICS_BACKEND": "dxmt", "ACTIVE_GRAPHICS_BACKEND": "dxmt"}
        for mode in ("0", "1"):
            env = launch | inherited | {"METALSHARP_CROSSARCHITECTURE": mode}
            result = subprocess.run(command, env=env, text=True, capture_output=True, check=True, timeout=5)
            for key in inherited:
                assert f"{key}=<unset>\n" in result.stdout
            assert f"METALSHARP_CROSSARCHITECTURE={mode}\n" in result.stdout
            assert "renderer-waiter-clean" in result.stdout

        # With no explicit renderer selected, these values model the runtime
        # variables inherited by a different launch through LaunchServices.
        clean = subprocess.run(command, env=launch | {marker: ""}, text=True, capture_output=True, check=True, timeout=5)
        assert all(line.endswith("=<unset>") for line in clean.stdout.splitlines())

        for invalid_path in (str(moltenvk) + ":/other", str(root / "missing")):
            rejected = subprocess.run(command, env=launch | {"MIPLAY_VKD3D_LIBRARY_PATH": invalid_path},
                                      text=True, capture_output=True, timeout=5)
            assert rejected.returncode == 78 and "invalid VKD3D relay" in rejected.stderr
        (moltenvk / "libvulkan.1.dylib").unlink()
        (moltenvk / "libvulkan.1.dylib").symlink_to("../other.dylib")
        rejected = subprocess.run(command, env=launch, text=True, capture_output=True, timeout=5)
        assert rejected.returncode == 78 and "invalid VKD3D relay" in rejected.stderr
        print("PASS renderer-relay-and-waiter-isolation", flush=True)

        forge = {
            "GRAPHICS_BACKEND": "d3dmetal",
            "D3DMETAL_RUNTIME_DIR": str(root / "private GPTK"),
            "D3DMETAL_UNIXLIB_DIR": str(root / "runtime/lib/wine/x86_64-unix"),
            "D3DMETAL_UPSCALER_PROFILE": "nvidia",
            "D3DM_VENDOR_ID": "0x10de",
            "D3DM_DEVICE_ID": "0x2684",
        }
        environment = dict(forge, WFDXCOMPAT_RUNTIME_DIR="/old/runtime", WINEUSYNC="1",
                           WINEPREFIX=str(prefix), MIPLAY_WAIT_WINESERVER=str(server),
                           MIPLAY_TEST_CHECK_RENDERER_WAITER="1",
                           MIPLAY_ALLOWED_RUNTIME_VARIABLES=",".join(sorted([*forge, "MIPLAY_WAIT_WINESERVER"])))
        result = subprocess.run([helper, loader, "--renderer-env"], env=environment, text=True,
                                capture_output=True, timeout=5, check=True)
        assert "renderer-waiter-clean" in result.stdout
        for key, value in forge.items():
            assert f"{key}={value}\n" in result.stdout
        for key in ("WFDXCOMPAT_RUNTIME_DIR", "WINEUSYNC"):
            assert f"{key}=<unset>\n" in result.stdout
        print("PASS wineforge-relay-and-waiter-isolation", flush=True)


if __name__ == "__main__":
    main()
