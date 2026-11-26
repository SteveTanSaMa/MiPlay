#!/usr/bin/env python3
"""Build a single-hop MiPlay CDC archive between two approved Wine releases."""

import argparse
import base64
from contextlib import contextmanager, ExitStack
import ctypes
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "WineCompatibility"))
from wine_catalog import DISTRIBUTIONS, load_distribution, load_manifest, relative_path

MAGIC = b"MIPCDCF1"
MAX_MANIFEST_SIZE = 16 * 1024 * 1024

DARWIN = ctypes.CDLL(None, use_errno=True)
DARWIN.listxattr.argtypes = [ctypes.c_char_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int]
DARWIN.listxattr.restype = ctypes.c_ssize_t
DARWIN.getxattr.argtypes = [
    ctypes.c_char_p, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_uint32, ctypes.c_int
]
DARWIN.getxattr.restype = ctypes.c_ssize_t
XATTR_NOFOLLOW = 1


def file_sha256(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def read_attributes(path):
    path_bytes = os.fsencode(path)
    size = DARWIN.listxattr(path_bytes, None, 0, XATTR_NOFOLLOW)
    if size < 0:
        raise OSError(ctypes.get_errno(), "listxattr", path)
    if not size:
        return {}
    names = ctypes.create_string_buffer(size)
    if DARWIN.listxattr(path_bytes, names, size, XATTR_NOFOLLOW) != size:
        raise OSError(ctypes.get_errno(), "listxattr", path)
    attributes = {}
    for name in names.raw.rstrip(b"\0").split(b"\0"):
        # macOS assigns provenance when the image is opened on the build host.
        if name == b"com.apple.provenance":
            continue
        length = DARWIN.getxattr(path_bytes, name, None, 0, 0, XATTR_NOFOLLOW)
        if length < 0:
            raise OSError(ctypes.get_errno(), "getxattr", path)
        value = ctypes.create_string_buffer(length)
        if DARWIN.getxattr(path_bytes, name, value, length, 0, XATTR_NOFOLLOW) != length:
            raise OSError(ctypes.get_errno(), "getxattr", path)
        attributes[name.decode("utf-8")] = base64.b64encode(value.raw).decode("ascii")
    return attributes


def utf8_path(path):
    if not path or any(ord(c) < 32 or ord(c) == 127 or c == "\\" for c in path):
        raise ValueError(f"unsupported runtime path {path!r}")
    return path.encode("utf-8")


def valid_symlink(path, target):
    utf8_path(target)
    parts = list(PurePosixPath(path).parent.parts)
    link = PurePosixPath(target)
    if link.is_absolute():
        return False
    for part in link.parts:
        if part == "..":
            if not parts:
                return False
            parts.pop()
        else:
            parts.append(part)
    return bool(parts)


def scan_target(root):
    entries = {}
    for directory, folders, files in os.walk(root, followlinks=False):
        for name in [*folders, *files]:
            if name == ".DS_Store":
                continue
            path = Path(directory) / name
            relative_path = path.relative_to(root).as_posix()
            utf8_path(relative_path)
            result = path.lstat()
            mode = stat.S_IMODE(result.st_mode)
            if mode & ~0o777:
                raise ValueError(f"unsupported runtime mode for {relative_path}")
            entry = {"path": relative_path, "mode": mode, "mtimeNS": result.st_mtime_ns}
            attributes = read_attributes(path)
            if attributes:
                entry["xattrs"] = attributes
            if stat.S_ISDIR(result.st_mode):
                entry["type"] = "directory"
            elif stat.S_ISREG(result.st_mode):
                entry["type"] = "file"
                entry["size"] = result.st_size
            elif stat.S_ISLNK(result.st_mode):
                entry["type"] = "symlink"
                entry["target"] = os.readlink(path)
                if not valid_symlink(relative_path, entry["target"]):
                    raise ValueError(f"unsafe symlink {relative_path}")
            else:
                raise ValueError(f"unsupported runtime file {relative_path}")
            entries[relative_path] = entry
    return entries


def read_hash_rows(path):
    with path.open(encoding="utf-8") as file:
        for line in file:
            relative_path, size, file_hash = line.rstrip("\n").split("\t")
            yield {"path": relative_path, "size": int(size), "sha256": file_hash}


def build_manifest(target, work):
    entries = scan_target(target)
    base_files = list(read_hash_rows(work / "base.tsv"))
    target_files = iter(read_hash_rows(work / "target.tsv"))
    used_files = set()
    base_reused_size = 0
    chunk_count = 0
    with (work / "layout.tsv").open(encoding="ascii") as layout:
        for line in layout:
            if line == "F\n":
                file = next(target_files)
                entry = entries[file["path"]]
                if entry["type"] != "file" or entry["size"] != file["size"]:
                    raise ValueError(f"target changed while indexing: {file['path']}")
                entry["sha256"] = file["sha256"]
                entry["chunks"] = []
                continue
            source, offset, length = map(int, line.rstrip("\n").split("\t"))
            chunk_count += 1
            if source >= 0:
                used_files.add(source)
                base_reused_size += length
            entry["chunks"].append([source, offset, length])
    if next(target_files, None) is not None:
        raise ValueError("target files and chunk index differ")

    # Remove unused baseline files so reconstruction never reads them.
    base_indices = sorted(used_files)
    remap = {old_index: i for i, old_index in enumerate(base_indices)}
    payload_size = (work / "payload").stat().st_size
    for entry in entries.values():
        if entry["type"] != "file":
            continue
        if sum(chunk[2] for chunk in entry["chunks"]) != entry["size"]:
            raise ValueError(f"invalid chunk lengths for {entry['path']}")
        for chunk in entry["chunks"]:
            source, offset, length = chunk
            source_size = base_files[source]["size"] if source >= 0 else payload_size
            if offset < 0 or length <= 0 or offset + length > source_size:
                raise ValueError(f"invalid chunk range for {entry['path']}")
            if source >= 0:
                chunk[0] = remap[source]
    manifest = {
        "baseFiles": [base_files[i] for i in base_indices],
        "entries": [entries[path] for path in sorted(entries, key=utf8_path)],
        "payloadSize": payload_size,
    }
    return manifest, {"baseReusedBytes": base_reused_size, "chunkCount": chunk_count}


def pack_archive(manifest, payload, archive_path):
    manifest_data = json.dumps(manifest, ensure_ascii=False, separators=(",", ":"), sort_keys=True).encode("utf-8")
    if len(manifest_data) > MAX_MANIFEST_SIZE:
        raise ValueError("manifest exceeds MiPlay's acceptance limit")
    with archive_path.open("xb") as output:
        with subprocess.Popen(["zstd", "-T2", "-6", "-q", "--check", "-"], stdin=subprocess.PIPE, stdout=output) as pack:
            pack.stdin.write(MAGIC)
            pack.stdin.write(struct.pack("<I", len(manifest_data)))
            pack.stdin.write(manifest_data)
            with payload.open("rb") as input_file:
                shutil.copyfileobj(input_file, pack.stdin)
            pack.stdin.close()
            if pack.wait() != 0:
                raise RuntimeError("Zstandard compression failed")


def verify_reconstruction(base, manifest, payload):
    # The index uses a rolling hash to find boundaries and SHA-256 to identify
    # reusable blocks. Verify the file contents after combining all references.
    base_files = manifest["baseFiles"]
    descriptors = {}
    try:
        with payload.open("rb") as payload_file:
            for entry in manifest["entries"]:
                if entry["type"] != "file":
                    continue
                checksum = hashlib.sha256()
                for source, offset, length in entry["chunks"]:
                    if source == -1:
                        descriptor = payload_file.fileno()
                    else:
                        if source not in descriptors:
                            if len(descriptors) == 128:
                                os.close(descriptors.pop(next(iter(descriptors))))
                            source_file = base / base_files[source]["path"]
                            descriptors[source] = os.open(source_file, os.O_RDONLY | os.O_NOFOLLOW)
                        descriptor = descriptors[source]
                    block = os.pread(descriptor, length, offset)
                    if len(block) != length:
                        raise RuntimeError(f"short chunk while verifying {entry['path']}")
                    checksum.update(block)
                if checksum.hexdigest() != entry["sha256"]:
                    raise RuntimeError(f"reconstruction mismatch: {entry['path']}")
    finally:
        for descriptor in descriptors.values():
            os.close(descriptor)


def runtime_root(parent, engine_path):
    runtime = parent / relative_path(engine_path)
    if runtime.resolve(strict=True) != runtime or not (runtime / "lib/wine").is_dir():
        raise ValueError(f"Invalid engine layout: {engine_path}")
    for executable in (runtime / "bin/wine", runtime / "bin/wineserver"):
        resolved = executable.resolve(strict=True)
        if (not resolved.is_relative_to(runtime) or not resolved.is_file()
                or not os.access(resolved, os.X_OK)):
            raise ValueError(f"Invalid runtime executable: {executable}")
    return runtime


@contextmanager
def open_runtime(archive, work, package):
    if package["kind"] == "tarXZ":
        work.mkdir()
        subprocess.run(["/usr/bin/tar", "-xJf", str(archive), "-C", str(work)], check=True)
        yield runtime_root(work, package["enginePath"])
        return
    if package["kind"] != "diskImage":
        raise ValueError(f"Unsupported Wine archive format: {package['kind']}")
    team = package["teamID"]
    if not re.fullmatch(r"[A-Z0-9]{10}", team):
        raise ValueError("Missing or invalid developer team for a Wine disk image")
    signer = f'anchor apple generic and certificate leaf[subject.OU] = "{team}"'
    app_path = relative_path(package["appPath"])
    mount = work
    mount.mkdir()
    subprocess.run([
        "/usr/bin/hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", str(mount), str(archive)
    ], check=True, stdout=subprocess.DEVNULL)
    try:
        app = mount / app_path
        if app.resolve(strict=True) != app or not app.is_dir():
            raise ValueError(f"Invalid application path in Wine disk image: {app_path}")
        runtime = runtime_root(app, package["enginePath"])
        subprocess.run([
            "/usr/bin/codesign", "--verify", "--strict", "-R=" + signer,
            str(app), str(runtime / "bin/wine"), str(runtime / "bin/wineserver")
        ], check=True)
        yield runtime
    finally:
        subprocess.run(["/usr/bin/hdiutil", "detach", str(mount)], check=True, stdout=subprocess.DEVNULL)


def verify_archive(path, tag, asset):
    archive = path.resolve(strict=True)
    size, sha256 = asset["size"], asset["sha256"]
    if not isinstance(size, int) or size <= 0 or not re.fullmatch(r"[0-9a-f]{64}", sha256):
        raise ValueError(f"Invalid approved archive metadata for {tag}")
    if not archive.is_file() or archive.stat().st_size != size or file_sha256(archive) != sha256:
        raise ValueError(f"archive does not match the pinned {tag} release")
    return archive


def archive_selection(args):
    cdc = load_manifest(DISTRIBUTIONS)["cdc"]
    target_tag = args.target_tag
    if args.stable_archive:
        legacy_target = cdc["legacyTargetTag"]
        base_tag = load_distribution(legacy_target)["differential"]["baselineTag"]
        base_path = args.stable_archive
        if args.baseline_tag or (target_tag and target_tag != legacy_target):
            raise ValueError("--stable-archive uses the registered legacy baseline and target")
        target_tag = legacy_target
    elif args.wineforge_base_dmg:
        if args.baseline_tag:
            raise ValueError("Use --baseline-archive with --baseline-tag to select another baseline")
        base_tag = cdc["wineForgeBaselineTag"]
        base_path = args.wineforge_base_dmg
    else:
        if not args.baseline_tag:
            raise ValueError("--baseline-archive requires --baseline-tag")
        base_tag = args.baseline_tag
        base_path = args.baseline_archive
    if not target_tag:
        raise ValueError("--target-tag must identify an approved Wine distribution")

    base = load_distribution(base_tag)
    target = load_distribution(target_tag)
    if base_tag == target_tag or base["asset"]["sha256"] == target["asset"]["sha256"]:
        raise ValueError("baseline and target must be different releases")
    if args.target_sha256 and args.target_sha256 != target["asset"]["sha256"]:
        raise ValueError(f"--target-sha256 does not match the registered {target_tag} SHA-256")
    differential = target.get("differential") or {}
    if base_tag == differential.get("baselineTag"):
        name = differential["name"]
    else:
        name = f"{target_tag}-from-{base_tag}-4KiB.cdc.zst"
    if len(relative_path(name).parts) != 1 or not name.endswith(".cdc.zst"):
        raise ValueError("Invalid CDC output name")
    return base_tag, base, base_path, target_tag, target, name


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    baseline = parser.add_mutually_exclusive_group(required=True)
    baseline.add_argument("--baseline-archive", type=Path, help="official archive for the registered baseline")
    baseline.add_argument("--stable-archive", type=Path, help="official stable archive for the legacy patch")
    baseline.add_argument("--wineforge-base-dmg", type=Path, help="official archive for the registered WineForge baseline")
    parser.add_argument("--baseline-tag", help="approved runtime tag for --baseline-archive")
    parser.add_argument("--target-archive", "--wineforge-dmg", type=Path, required=True,
                        help="official archive for the registered target")
    parser.add_argument("--target-tag", help="approved runtime tag (implicit for the legacy patch)")
    parser.add_argument("--target-sha256", help="optional check against the registered target digest")
    parser.add_argument("--output-dir", type=Path, required=True)
    args = parser.parse_args()

    if not shutil.which("zstd"):
        parser.error("zstd is required")
    try:
        base_tag, base_policy, base_path, target_tag, target_policy, asset_name = archive_selection(args)
        base_archive = verify_archive(base_path, base_tag, base_policy["asset"])
        target_archive = verify_archive(args.target_archive, target_tag, target_policy["asset"])
    except (OSError, ValueError, KeyError, TypeError) as error:
        parser.error(str(error))
    output_dir = args.output_dir.resolve()
    output_dir.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory(prefix=".wine-cdc-build-", dir=output_dir) as temporary:
        work = Path(temporary)
        indexer = work / "indexer"
        subprocess.run([
            "/usr/bin/clang++", "-std=c++20", "-O3", "-Wall", "-Wextra", "-o", str(indexer),
            str(Path(__file__).with_name("index_wine_cdc.cpp"))
        ], check=True)
        with ExitStack() as mounts:
            base = mounts.enter_context(open_runtime(base_archive, work / "baseline", base_policy["archive"]))
            runtime = mounts.enter_context(open_runtime(target_archive, work / "target", target_policy["archive"]))
            subprocess.run([str(indexer), str(base), str(runtime), str(work)], check=True)
            manifest, stats = build_manifest(runtime, work)
            verify_reconstruction(base, manifest, work / "payload")
        candidate = work / asset_name
        pack_archive(manifest, work / "payload", candidate)
        report = {
            "assetName": asset_name,
            "archiveSHA256": file_sha256(candidate),
            "archiveSize": candidate.stat().st_size,
            "baseTag": base_tag,
            "baseArchiveSHA256": base_policy["asset"]["sha256"],
            "baseFiles": len(manifest["baseFiles"]),
            "targetTag": target_tag,
            "targetArchiveSHA256": target_policy["asset"]["sha256"],
            "entries": len(manifest["entries"]),
            "targetFileBytes": sum(entry.get("size", 0) for entry in manifest["entries"]),
            "payloadSize": manifest["payloadSize"],
            **stats,
        }
        if target_policy["archive"]["kind"] == "diskImage":
            report["targetDMGSHA256"] = report["targetArchiveSHA256"]
        report_path = work / asset_name.replace(".cdc.zst", ".json")
        report_path.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        candidate.replace(output_dir / asset_name)
        report_path.replace(output_dir / report_path.name)
        print(json.dumps(report, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
