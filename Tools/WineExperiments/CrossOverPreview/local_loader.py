"""Pair a local 11.23 build with an intact, verified 11.22 loader in a new directory."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile

from assemble import LOADER, digest, inspect, require

IDENTIFIER = "com.riverfog7.wine"
TEAM = "QNY65H4MK6"
BINARY_SHA = "7e5a6896afce699a698f932da4b4cf6be108e6eddb92d9e230501b91e9553ec6"
PROFILE_SHA = "0e5889e396646ce491e72c62a6c42278324e0d1da372a1989c64e4577918d22e"


def verify(app):
    require(not app.is_symlink() and not any(p.is_symlink() for p in app.rglob("*")), app)
    require(digest(app / "Contents/MacOS/wine") == BINARY_SHA, "Unexpected loader")
    require(digest(app / "Contents/embedded.provisionprofile") == PROFILE_SHA, "Unexpected profile")
    rule = f'anchor apple generic and identifier "{IDENTIFIER}" and certificate leaf[subject.OU] = "{TEAM}"'
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "-R=" + rule, app], check=True)


def pair(source, donor, dest):
    require(not dest.exists() and not dest.is_symlink(), dest)
    require(not dest.is_relative_to(source) and not dest.is_relative_to(donor), dest)
    verify(donor / LOADER)
    inspect(source)
    info = json.loads((source / "build-info.json").read_text())
    require(info["wine"] == "11.23" and info["loaderSignature"] == "adhoc", source)
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        target = Path(tmp) / "runtime"
        subprocess.run(["/bin/cp", "-cR", source, target], check=True)
        app = target / LOADER
        app.rename(Path(tmp) / "original.app")
        subprocess.run(["/usr/bin/ditto", donor / LOADER, app], check=True)
        verify(app)
        inspect(target, IDENTIFIER, "11.22")
        files = {str(p.relative_to(target)): digest(p) for p in target.rglob("*")
                 if p.is_file() and not p.is_symlink() and p != target / "build-info.json"}
        links = {str(p.relative_to(target)): str(p.readlink()) for p in target.rglob("*") if p.is_symlink()}
        def core(items):
            return {k: v for k, v in items.items() if not k.startswith(LOADER + "/")}
        require(core(files) == core(info["files"]) and links == info["links"], "Unexpected runtime changes")
        info.update(files=files, loaderSignature="original-11.22", loaderIdentifier=IDENTIFIER,
                    loaderTeam=TEAM, status="local-experiment", launchTested=False)
        (target / "build-info.json").write_text(json.dumps(info, indent=2) + "\n")
        target.rename(dest)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("source", "donor", "output"):
        parser.add_argument(arg, type=Path)
    args = parser.parse_args()
    pair(args.source.resolve(), args.donor.resolve(), args.output.absolute())
