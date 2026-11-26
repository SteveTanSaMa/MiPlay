#!/usr/bin/env python3
"""Build a registered MiPlay Wine compatibility patch."""

import argparse
import os
from pathlib import Path
import re
import subprocess
import sys

from wine_catalog import (ASSETS, PROJECT, default_tag, digest, installed_root, load_distribution, load_profile,
                          load_profiles, relative_path, stock_module)


RECIPES = {
    "crossover": {
        "audio": "WineAudio/build_driver.sh",
        "haptics": "WineDualSense/build_drivers.sh",
        "input": "WineDualSense/build_dinput.sh",
        "window": "WineWindow/build_driver.sh",
        "exit": "WineExit/build_driver.sh",
    },
    "wineforge": {
        "audio": "WineAudio/build_wineforge_driver.sh",
        "haptics": "WineDualSense/build_wineforge_drivers.sh",
        "window-driver": "WineWindow/build_wineforge_driver.sh",
        "window-loader": "WineWindow/build_wineforge_loader.sh",
        "password-fallback": "WineFonts/build_wineforge_password_mask.sh",
    },
}


def prepare(arguments):
    """Supply verified stock paths and source coordinates to a shell recipe."""
    parser = argparse.ArgumentParser(prog=f"{Path(__file__).name} prepare")
    parser.add_argument("tag")
    parser.add_argument("roles", nargs="+")
    parser.add_argument("--family", choices=RECIPES)
    parser.add_argument("--runtime", type=Path)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--input-stock", type=Path)
    parser.add_argument("--require", action="append", default=[])
    parser.add_argument("--allow-missing-default-runtime", action="store_true")
    args = parser.parse_args(arguments)
    if not args.tag and not args.family:
        parser.error("provide an approved runtime tag or a recipe family")
    tag = args.tag or default_tag(args.family)
    distribution = load_distribution(tag)
    if args.family and distribution["family"] != args.family:
        parser.error(f"{tag} does not use the {args.family} source recipes")
    profile = load_profile(tag)
    source = profile["source"]
    for field, pattern in {
        "repository": r"[\w.-]+/[\w.-]+",
        "revision": r"[0-9a-f]{40}",
        "sha256": r"[0-9a-f]{64}",
        "directory": r"[\w.-]+",
    }.items():
        if not re.fullmatch(pattern, source[field]) or ".." in source[field].split("/"):
            raise ValueError(f"Invalid source {field} in Wine catalog for {tag}")
    if source["directory"] == ".":
        raise ValueError(f"Invalid source directory in Wine catalog for {tag}")
    support = Path.home() / "Library/Application Support/MiPlay"
    runtime = (args.runtime or installed_root(support, tag)).expanduser().resolve()
    requirements = dict.fromkeys(args.require)
    outputs = set()
    for role in args.roles:
        module = stock_module(profile, role)
        requirements.update(dict.fromkeys((module, *profile["requirements"].get(role, []))))
        outputs.add(relative_path(profile["artifacts"][role]).parent)
    if len(outputs) != 1:
        raise ValueError("Each build recipe must write to one artifact directory")
    output = (args.output or (ASSETS / outputs.pop())).expanduser().resolve()
    if output == runtime or runtime in output.parents:
        raise ValueError("Build output must be outside the installed Wine runtime")
    input_module = stock_module(profile, "input") if "input" in args.roles else None
    input_stock = (args.input_stock.expanduser().resolve() if args.input_stock else
                   runtime / input_module if input_module else None)
    verify_stock = not (args.allow_missing_default_runtime and not args.runtime and not runtime.exists())
    if not verify_stock:
        print(f"No installed {tag} runtime found. Verifying the source archive for a source-only build.",
              file=sys.stderr)
    for module in requirements:
        expected = profile["stock"][module]
        if not re.fullmatch(r"[0-9a-f]{64}", expected):
            raise ValueError(f"Invalid SHA-256 for {module}")
        if not verify_stock:
            continue
        path = input_stock if module == input_module else runtime / relative_path(module)
        if not path.is_file():
            raise ValueError(f"Missing stock file: {path}")
        if digest(path) != expected:
            raise ValueError(f"Stock SHA-256 does not match {tag}: {path}")
        print(f"{path}: verified", file=sys.stderr)

    values = (runtime, output, f'https://codeload.github.com/{source["repository"]}/tar.gz/{source["revision"]}',
              source["sha256"], source["directory"], input_stock or "", tag)
    for value in values:
        if "\n" in str(value):
            raise ValueError("Wine build paths cannot contain a newline")
        print(value)


def main(arguments):
    if arguments[:1] == ["prepare"]:
        prepare(arguments[1:])
        return 0
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tag", nargs="?")
    parser.add_argument("feature", nargs="?")
    parser.add_argument("--runtime", type=Path, help="directory containing the original runtime")
    parser.add_argument("--source", type=Path, help="local copy of the pinned source archive")
    parser.add_argument("--output", type=Path, help="destination directory for built artifacts")
    parser.add_argument("--list", action="store_true", help="list registered runtime and feature pairs")
    args = parser.parse_args(arguments)
    if args.list:
        for tag in load_profiles():
            features = RECIPES.get(load_distribution(tag)["family"])
            if features:
                print(f"{tag}: {', '.join(features)}")
        return 0
    if not args.tag or not args.feature:
        parser.error("provide a runtime tag and feature or use --list")
    load_profile(args.tag)
    recipe = RECIPES.get(load_distribution(args.tag)["family"], {}).get(args.feature)
    if not recipe:
        parser.error(f"no recipe registered for {args.tag} / {args.feature}; use --list")
    env = os.environ.copy()
    env["MIPLAY_WINE_RUNTIME_TAG"] = args.tag
    for key, path in (("MIPLAY_WINE_RUNTIME", args.runtime), ("MIPLAY_WINE_SOURCE", args.source),
                      ("MIPLAY_WINE_BUILD_OUTPUT", args.output)):
        if path is not None:
            env[key] = str(path.expanduser().resolve())
    return subprocess.run(["bash", str(PROJECT / "Tools" / recipe)], env=env, check=False).returncode


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (ValueError, OSError, KeyError) as error:
        sys.exit(str(error))
