#!/usr/bin/env python3
"""Register a pinned WineForge release into the bundled catalog and profile.

Computes the DMG identity and the stock module hashes from an extracted
engine root, then appends a wine-distributions.json entry and a
wine-compatibility.json profile cloned from a template tag.
"""

import argparse
import hashlib
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from wine_catalog import DISTRIBUTIONS, MANIFEST, load_manifest  # noqa: E402


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def write(path: Path, document: dict) -> None:
    text = json.dumps(document, indent=2, ensure_ascii=False) + "\n"
    path.write_text(text, encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--tag", required=True)
    parser.add_argument("--template", default="wineforge-11.22-0.6.0.9")
    parser.add_argument("--wine-version", required=True)
    parser.add_argument("--selection-id", required=True)
    parser.add_argument("--release-tag", required=True)
    parser.add_argument("--asset", required=True, type=Path)
    parser.add_argument("--asset-name", default=None,
                        help="upstream asset filename (defaults to the local file name)")
    parser.add_argument("--source-revision", required=True)
    parser.add_argument("--source-sha", required=True)
    parser.add_argument("--source-directory", required=True)
    parser.add_argument("--engine-root", required=True, type=Path)
    args = parser.parse_args()

    distributions = load_manifest(DISTRIBUTIONS)
    manifest = load_manifest(MANIFEST)
    if args.tag in distributions["distributions"] or args.tag in manifest["profiles"]:
        raise SystemExit(f"Tag already registered: {args.tag}")
    if args.template not in distributions["distributions"]:
        raise SystemExit(f"Unknown template: {args.template}")
    if not args.asset.is_file():
        raise SystemExit(f"Missing asset: {args.asset}")

    base_distribution = distributions["distributions"][args.template]
    base_profile = manifest["profiles"][args.template]

    missing = [key for key in base_profile["stock"] if not (args.engine_root / key).is_file()]
    if missing:
        raise SystemExit("Engine root is missing stock modules: " + ", ".join(missing))
    stock = {key: sha256(args.engine_root / key) for key in base_profile["stock"]}

    entry = json.loads(json.dumps(base_distribution))
    entry["selectionID"] = args.selection_id
    entry["displayName"] = f"Wine {args.wine_version} x86_64（WineForge）"
    entry["source"]["releaseTag"] = args.release_tag
    entry["asset"]["name"] = args.asset_name or args.asset.name
    entry["asset"]["size"] = args.asset.stat().st_size
    entry["asset"]["sha256"] = sha256(args.asset)
    entry["officialArchiveCacheName"] = f"WineForge-{args.wine_version}-official.dmg"
    distributions["distributions"][args.tag] = entry

    profile = json.loads(json.dumps(base_profile))
    profile["source"] = {
        "repository": base_profile["source"]["repository"],
        "revision": args.source_revision,
        "sha256": args.source_sha,
        "directory": args.source_directory,
    }
    profile["stock"] = stock
    profile["artifacts"] = {
        role: path.replace(args.template, args.tag, 1)
        for role, path in base_profile["artifacts"].items()
    }
    manifest["profiles"][args.tag] = profile

    write(DISTRIBUTIONS, distributions)
    write(MANIFEST, manifest)
    print(json.dumps({
        "tag": args.tag,
        "selectionID": entry["selectionID"],
        "asset": {"name": entry["asset"]["name"], "size": entry["asset"]["size"],
                  "sha256": entry["asset"]["sha256"]},
        "source": profile["source"],
        "stock": stock,
    }, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
