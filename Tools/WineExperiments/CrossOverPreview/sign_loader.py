"""Sign a fresh copy only, using an explicitly supplied profile and certificate."""
import argparse
import datetime
import hashlib
import json
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile

from assemble import BUNDLE_ID, LOADER, digest, inspect, require

CAPABILITY = "com.apple.developer.cross-architecture-support"
TEAM = "com.apple.developer.team-identifier"
APP = "com.apple.application-identifier"


def claims(profile, fingerprint):
    ent = profile["Entitlements"]
    require(profile["ExpirationDate"] > datetime.datetime.utcnow(), "Expired profile")
    require(ent.get(CAPABILITY) is True, "Cross-architecture support not granted")
    require(ent.get(TEAM) in profile["TeamIdentifier"], "Unexpected team")
    require(ent.get(APP) in {prefix + "." + BUNDLE_ID for prefix in profile["ApplicationIdentifierPrefix"]},
            "Wrong application identifier")
    require(fingerprint in {hashlib.sha1(cert).hexdigest() for cert in profile["DeveloperCertificates"]},
            "Signing certificate not listed in profile")
    return {key: ent[key] for key in (CAPABILITY, TEAM, APP)}


def sign(source, dest, profile, fingerprint):
    require(re.fullmatch("[0-9a-f]{40}", fingerprint), "Supply a SHA-1 certificate fingerprint")
    raw = profile.read_bytes()
    decoded = subprocess.check_output(["/usr/bin/security", "cms", "-D"], input=raw)
    entitlements = claims(plistlib.loads(decoded), fingerprint)
    inspect(source)
    info = json.loads((source / "build-info.json").read_text())
    require(info["loaderSignature"] == "adhoc", "Expected a development build")
    require(not dest.exists() and not dest.is_symlink(), dest)
    with tempfile.TemporaryDirectory(dir=dest.parent) as folder:
        target = Path(folder) / "runtime"
        shutil.copytree(source, target, symlinks=True)
        app = target / LOADER
        with (app / "Contents/embedded.provisionprofile").open("xb") as stream:
            stream.write(raw)
        plist = Path(folder) / "claims.plist"
        plist.write_bytes(plistlib.dumps(entitlements))
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", fingerprint, "--entitlements", plist, app],
                       check=True)
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", app], check=True)
        actual = subprocess.check_output(["/usr/bin/codesign", "-d", "--entitlements", ":-", app])
        require(plistlib.loads(actual) == entitlements, "Unexpected signed entitlements")
        inspect(target)
        info["loaderSignature"] = "profile-signed"
        info["files"] = {str(f.relative_to(target)): digest(f) for f in sorted(target.rglob("*"))
                         if f.is_file() and not f.is_symlink() and f != target / "build-info.json"}
        (target / "build-info.json").write_text(json.dumps(info, indent=2) + "\n")
        target.rename(dest)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("source", "output", "profile"):
        parser.add_argument(arg, type=Path)
    parser.add_argument("certificate_sha1")
    args = parser.parse_args()
    sign(args.source, args.output.absolute(), args.profile, args.certificate_sha1.lower())
