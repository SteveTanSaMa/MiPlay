#!/usr/bin/env python3
"""Offline comparison of the v2.1.0 CrossOver Preview sources and shipping manifests.

The input directory contains the four release downloads named below. Supply a
MacGameFix v2.1.0 checkout and optionally the Wine 11.23 GitHub source archive.
No code from the downloads is run and no installed Wine tree is consulted.
"""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path, PurePosixPath
import re
import subprocess
import tarfile
import tempfile


BUILD = "27.0.0.41428"
SOURCE = "wine-source-crossover-preview-20261211.tar.xz"
SHA256 = {
    SOURCE: "19d0b30d10adb560dc51ef66a08d79e9dc932ea11a7e7e4824fbb3e744404b8b",
    "catalog.json": "09949e79468c731b23bc2dda011ab33da6f54528b75d115ff5757e22796e9b6e",
    "modules.json": "5963db832d4e6a03a4eb36b4f64d17d08e87b93aea75f0867b2978e654966ebb",
    "plugins.json": "de41aefbb28348a24f63a236ed48568d1986e74ca6998c9eab322e42dad5e927",
}
SERIES_SHA256 = "28f3b0b27db8b16152e2cf4ac7ae9213d577eb7b603d009aacc2cf0b0cdbab53"
CONFIG_SHA256 = "89fb29ccb0add959021d8aa91410ceb000f3873139caa4d20e27895c371386ed"
BUILD_SHA256 = "01712286e958bccaf8ef5b66dc46e992966174df7cd55fcb260ad114569de0a7"
# wine-11.23, commit 6a4bd25bb98dd0a840bef4a5ee8e8f4e07f3a987. Ignore GitHub's
# archive timestamps, top-level directory name and compression parameters.
UPSTREAM_TREE_SHA256 = "37dcfcb86629889995eb6d9448b0728d5b1818576655588231aca8022f533d1e"
GAME = re.compile(r"yuanshen|genshin|zfgamebrowser|zfproxyweb|mihoyo|hoyoverse|原神", re.I)
GAME_BYTES = tuple(name.encode() for name in GAME.pattern.split("|"))
METALSHARP_REV = "00e93fb8c0536e968f4edb462bc8892fcf0d4d9e"
WAITS = {
    "dlls/ntdll/sync.c": ("RtlWaitOnAddress",),
    "dlls/ntdll/unix/sync.c": ("NtWaitForAlertByThreadId", "NtAlertThreadByThreadId"),
}


def digest(path):
    sha = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            sha.update(chunk)
    return sha.hexdigest()


def require(condition, message):
    if not condition:
        raise ValueError(message)


def inventory(archive, keep=(), game_hits=None):
    hashes, selected = {}, {}
    with tarfile.open(archive, "r|*") as stream:
        for entry in stream:
            if not entry.isfile():
                continue
            path = PurePosixPath(entry.name)
            require(not path.is_absolute() and ".." not in path.parts and len(path.parts) > 1, entry.name)
            name = "/".join(path.parts[1:])
            require(name not in hashes and entry.size <= 64 << 20, name)
            data = stream.extractfile(entry).read()
            if game_hits is not None:
                lower = data.lower()
                if GAME.search(name) or any(term in lower for term in GAME_BYTES):
                    game_hits.append(name)
            hashes[name] = hashlib.sha256(data).digest()
            if name in keep:
                selected[name] = data
    return hashes, selected


def compare_waits(source, files):
    def function(data, name):
        signature = b"\nNTSTATUS WINAPI " + name.encode() + b"("
        begin = data.index(signature)
        return data[begin:data.index(b"\n}", begin) + 2]

    for path, names in WAITS.items():
        metalsharp = subprocess.check_output(
            ["git", "--no-replace-objects", "-C", source, "show", f"{METALSHARP_REV}:{path}"])
        for name in names:
            same = function(files[path], name) == function(metalsharp, name)
            print(name, "identical source" if same else "different source")


def patch_groups(engine):
    root = engine / "patches/wine-11.23"
    require(digest(root / "build.conf") == CONFIG_SHA256, "Unexpected patch selection")
    series = sorted(root.glob("*.patch"))
    require(hashlib.sha256(b"".join(p.read_bytes() for p in series)).hexdigest() == SERIES_SHA256,
            "Patch series differs from v2.1.0")
    arm = re.search(r'^NTDLL_ARM64="([^"]+)"', (root / "build.conf").read_text(), re.M)
    by_name = {p.name: p for p in series}
    return {
        "arm_ntdll": [by_name[name] for name in arm[1].split()],
        "controllers": [p for p in series if int(p.name[:4]) <= 16 or p.name[:4] in ("0030", "0042")],
        "shared_window": [p for p in series if p.name.startswith("0043-")],
    }


def apply_to_copies(files, groups):
    for label, series in groups.items():
        with tempfile.TemporaryDirectory(prefix="miplay-wine-audit-") as folder:
            for name, data in files.items():
                target = Path(folder) / name
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(data)
            for patch in series:
                subprocess.run(["git", "apply", "--no-index", "--whitespace=nowarn", patch], cwd=folder, check=True)
            print(f"{label}: {len(series)} patches apply in order")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("downloads", type=Path)
    parser.add_argument("macgamefix", type=Path)
    parser.add_argument("--upstream", type=Path, help="wine-mirror/wine tag wine-11.23 tar.gz")
    parser.add_argument("--metalsharp-wine", type=Path, help="Local Git repository for MetalSharp 16 src/wine")
    args = parser.parse_args()
    for name, expected in SHA256.items():
        require(digest(args.downloads / name) == expected, f"Unexpected SHA-256 for {name}")
    engine = args.macgamefix.resolve() / "engine"
    modules = engine / "modules" / BUILD
    require(digest(modules / "built-for.json") == BUILD_SHA256, "Unexpected build manifest")
    built = json.loads((modules / "built-for.json").read_text())
    require(built["build"] == BUILD and built["patches"] == "wine-11.23", "Different CrossOver build")
    groups = patch_groups(engine)
    keep = {"VERSION"}
    if args.metalsharp_wine:
        keep.update(WAITS)
    for series in groups.values():
        for patch in series:
            keep.update(re.findall(r"^--- a/(\S+)", patch.read_text(), re.M))
    game_hits = []
    current, files = inventory(args.downloads / SOURCE, keep, game_hits)
    require(files["VERSION"].decode().strip() == built["wine"] == "Wine version 11.23", "Wine mismatch")
    print(built["crossover"], BUILD, built["wine"], f"({len(current)} regular files)")
    print("Wine source game name matches:", sorted(game_hits))
    if args.metalsharp_wine:
        compare_waits(args.metalsharp_wine, files)
    if args.upstream:
        base, _ = inventory(args.upstream)
        tree = hashlib.sha256(b"".join(k.encode() + b"\0" + v for k, v in sorted(base.items())))
        require(tree.hexdigest() == UPSTREAM_TREE_SHA256, "Unexpected upstream Wine tree")
        changed = {k for k in current.keys() & base.keys() if current[k] != base[k]}
        print(f"Changed {len(changed)}, added {len(current.keys() - base.keys())}, removed {len(base.keys() - current.keys())}")
        components = Counter("/".join(k.split("/")[:2]) if k.startswith("dlls/") else k.split("/")[0]
                             for k in sorted(changed))
        print("Most changed components:", components.most_common(10))
    releases = {name: json.loads((args.downloads / name).read_text()) for name in SHA256 if name.endswith(".json")}
    for name, release in releases.items():
        hits = sorted({m[0] for m in GAME.finditer(json.dumps(release, ensure_ascii=False))})
        print(f"{name}: {len(release['files'])} entries, game name matches: {hits}")
    published = {k.removeprefix(f"engine-{BUILD}-"): v for k, v in releases["modules.json"]["files"].items()
                 if k.startswith(f"engine-{BUILD}-")}
    shipped = []
    for relative, checksum in built["files"].items():
        require(re.fullmatch(r"(aarch64|x86_64)-(unix|windows)/[\w.]+", relative), relative)
        require(digest(modules / relative) == checksum, relative)
        name = relative.replace("/", "-")
        if name in published:
            require(published.pop(name) == checksum, f"Catalog mismatch: {name}")
            shipped.append(relative)
    require(not published, "Unexpected published module")
    print(f"Verified {len(built['files'])} build outputs, {len(shipped)} in release: "
          f"{dict(Counter(p.split('-')[0] for p in shipped))}")
    print("Published ARM modules:", ", ".join(sorted(p.split('/')[1] for p in shipped if p.startswith("aarch64-"))))
    apply_to_copies(files, groups)


if __name__ == "__main__":
    main()
