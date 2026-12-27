#!/usr/bin/env python3
"""Check bundled ARM driver build outputs, or record a freshly built group."""
import argparse
import hashlib
from pathlib import Path
import re
import struct
import tempfile


PROJECT = Path(__file__).resolve().parents[2]
MANIFEST = PROJECT / "MiPlay/Infrastructure/Graphics/ARMModuleManifest.swift"
GROUPS = {
    "cxpreview": dict.fromkeys(("winebus.so", "winecoreaudio.so", "winebus.sys", "mmdevapi.dll", "dinput8.dll"),
                               "wine-dualsense/cxpreview-1123-arm64"),
    "window": {"winemac.so": "wine-window/arm64"},
    "metalsharp": {
        "kernelbase.dll": "wine-window/metalsharp-16-arm64",
        **dict.fromkeys(("winebus.so", "winecoreaudio.so", "winebus.sys", "mmdevapi.dll", "dinput8.dll"),
                        "wine-dualsense/metalsharp-16-arm64"),
    },
}


def fingerprint(path):
    limit = (2 if path.name == "winemac.so" else 8) << 20
    if path.is_symlink() or not path.is_file() or not 64 <= path.stat().st_size <= limit:
        raise ValueError(f"Missing, linked or invalid ARM module: {path.name}")
    data = path.read_bytes()
    if path.suffix == ".so":
        magic, cpu, _, kind = struct.unpack_from("<4I", data)
        if (magic, cpu, kind) != (0xFEEDFACF, 0x0100000C, 6):
            raise ValueError(f"Expected an ARM64 Mach-O dylib: {path.name}")
    else:
        pe = struct.unpack_from("<I", data, 60)[0]
        if (data[:2] != b"MZ" or not 64 <= pe <= len(data) - 264 or
                data[pe:pe+6] != b"PE\0\0\x64\xaa" or data[pe+24:pe+26] != b"\x0b\x02"):
            raise ValueError(f"Expected an ARM64 PE32+ module: {path.name}")
    return hashlib.sha256(data).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--record", choices=GROUPS, help="Refresh just this group's Swift fingerprints after a build")
    args = parser.parse_args()
    original = updated = MANIFEST.read_text()
    for group, files in GROUPS.items():
        if args.record and args.record != group:
            continue
        for name, directory in files.items():
            value = fingerprint(PROJECT / "RuntimeAssets" / directory / name)
            if group == "cxpreview":
                name = "cxpreview/" + name
            pattern = rf'(?m)^        "{re.escape(name)}": "[0-9a-f]{{64}}",$'
            updated, count = re.subn(pattern, f'        "{name}": "{value}",', updated)
            if count != 1:
                raise ValueError(f"Missing or duplicate manifest entry: {name}")
    if updated != original:
        if not args.record:
            raise SystemExit("ARM module fingerprints differ from the reviewed build")
        with tempfile.NamedTemporaryFile(dir=MANIFEST.parent, prefix=".arm-modules-", mode="w",
                                         encoding="utf-8", delete=False) as stream:
            temporary = Path(stream.name)
            try:
                stream.write(updated)
                stream.flush()
                temporary.chmod(MANIFEST.stat().st_mode & 0o777)
                if MANIFEST.read_text() != original:
                    raise RuntimeError("ARM manifest changed during the build, recheck this group")
                temporary.replace(MANIFEST)
            finally:
                temporary.unlink(missing_ok=True)
    print(f"Verified ARM module fingerprints ({args.record or 'all groups'})")


if __name__ == "__main__":
    main()
