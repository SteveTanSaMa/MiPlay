"""Read build identities from the same catalog MiPlay uses for deployment."""

import hashlib
import json
from pathlib import Path


PROJECT = Path(__file__).resolve().parents[2]
ASSETS = PROJECT / "RuntimeAssets"
MANIFEST = ASSETS / "wine-compatibility.json"
DISTRIBUTIONS = ASSETS / "wine-distributions.json"


ROLE_TARGETS = {
    "windowDriver": "x86_64-unix/winemac.so",
    "windowLoader": "x86_64-unix/wine",
    "audio": "x86_64-unix/winecoreaudio.so",
    "hapticsUnixBus": "x86_64-unix/winebus.so",
    "hapticsAudio": "x86_64-unix/winecoreaudio.so",
    "hapticsWindowsBus": "x86_64-windows/winebus.sys",
    "hapticsMMDevice": "x86_64-windows/mmdevapi.dll",
    "input": "x86_64-windows/dinput8.dll",
    "exit": "x86_64-windows/ntdll.dll",
    "passwordFallback": "x86_64-windows/dwrite.dll",
    "crypt32": "x86_64-windows/crypt32.dll",
    "wintrust": "x86_64-windows/wintrust.dll",
}


def load_manifest(path):
    with path.open(encoding="utf-8") as stream:
        catalog = json.load(stream)
    if catalog.get("schemaVersion") != 1:
        raise ValueError(f"Unsupported Wine catalog schema in {path}")
    return catalog


def load_profiles():
    return load_manifest(MANIFEST)["profiles"]


def load_profile(tag):
    try:
        return load_profiles()[tag]
    except KeyError as error:
        raise ValueError(f"Unknown Wine compatibility runtime: {tag}") from error


def load_distribution(tag):
    try:
        return load_manifest(DISTRIBUTIONS)["distributions"][tag]
    except KeyError as error:
        raise ValueError(f"Unknown Wine distribution: {tag}") from error


def default_tag(family):
    catalog = load_manifest(DISTRIBUTIONS)
    try:
        tag = catalog["defaultTagsByFamily"][family]
        if catalog["distributions"][tag]["family"] != family:
            raise ValueError(f"Default Wine distribution does not belong to {family}: {tag}")
        return tag
    except KeyError as error:
        raise ValueError(f"Missing default Wine distribution for {family}") from error


def relative_path(value):
    parts = value.split("/")
    if (any(part in ("", ".", "..") for part in parts) or "\\" in value
            or any(ord(character) < 32 or ord(character) == 127 for character in value)):
        raise ValueError(f"Invalid relative catalog path: {value!r}")
    return Path(*parts)


def installed_root(support, tag):
    distribution_tag = relative_path(tag)
    if len(distribution_tag.parts) != 1:
        raise ValueError(f"Invalid Wine runtime tag: {tag!r}")
    catalog = load_manifest(DISTRIBUTIONS)
    if tag not in catalog["distributions"]:
        raise ValueError(f"Unknown Wine distribution: {tag}")
    if tag == catalog["defaultTag"]:
        return support / "WineVersions" / distribution_tag
    return support / "WineExperiments" / distribution_tag / "source" / "runtime"


def stock_module(profile, role):
    """Match the app's deployment slot and the filename written by the recipe."""
    target = ROLE_TARGETS[role]
    if Path(profile["artifacts"][role]).name != Path(target).name:
        raise ValueError(f"Artifact for {role} must be named {Path(target).name}")
    return f"lib/wine/{target}"


def digest(path):
    with Path(path).open("rb") as stream:
        sha256 = hashlib.sha256()
        for chunk in iter(lambda: stream.read(1 << 20), b""):
            sha256.update(chunk)
    return sha256.hexdigest()
