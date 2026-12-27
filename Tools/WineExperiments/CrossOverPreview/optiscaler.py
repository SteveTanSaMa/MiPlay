"""Prepare a pinned, offline ZZZ/D3DMetal experiment. Never execute DLLs or edit a game."""
from pathlib import Path
import argparse
import hashlib
import json
import re
import subprocess
from statistics import median
import tempfile

ROOT = Path(__file__).resolve().parents[3]
RELEASE = "https://github.com/vm99cs8fnw/OptiScaler-witcher3-skipspoof/releases/download/v0.9.4-witcher3-metalfx/OptiScaler-witcher3-metalfx-308613e-essentials.7z"
ARCHIVE = "ed775e658101a0501d6c17c92a1bb3268dfda9eba506c71306890f5a577968dd"
DLL = "dfdd7d02bf0e0bd012468a684c914cfe8c27f46648332745fab0680cb1847ddf"
INI = "2147b598bb09e9cf5fb66a61038f97b1ffbc09e0e2b56ef61262d26ced0da476"
LEGACY = "2e522873d2dec412c29f73096f1c1dc6bd8016dc40fd76fbeddd2eb7e226d3cb"


def sha(data):
    return hashlib.sha256(data).hexdigest()


def configure(data):
    if sha(data) != INI:
        raise ValueError("Unexpected upstream INI")
    text = data.decode("utf-8-sig")
    # nofg disables OptiFG only. This fork forwards the game's own Streamline calls.
    for line in ("Dx12Upscaler=dlss", "PassThrough=true", "FGInput=nofg", "FGOutput=nofg"):
        if line not in text.splitlines():
            raise ValueError(line)
    settings = dict(NvngxPath=r"C:\windows\system32\nvngx.dll", Dxgi="false",
                    EnableDlssInputs="true", EnableFsr2Inputs="false", EnableFsr3Inputs="false",
                    EnableXeSSInputs="false", LoadAsiPlugins="false", LoadSpecialK="false",
                    LoadReshade="false", LogToFile="true", LogLevel="2", LogAsync="true")
    for key, value in settings.items():
        text, count = re.subn(r"(?m)^" + key + r"=auto(?=\r?$)", lambda m: key + "=" + value, text)
        if count != 1:
            raise ValueError(key)
    return text.encode()


def prepare(archive):
    raw = archive.read_bytes()
    if sha(raw) != ARCHIVE:
        raise ValueError("Unexpected OptiScaler archive")
    output = ROOT / "RuntimeAssets/ZZZ-MetalFX-308613e"
    output.parent.mkdir(exist_ok=True)
    if output.exists() or output.is_symlink():
        raise FileExistsError(output)
    with tempfile.TemporaryDirectory(dir=output.parent) as tmp:
        folder = Path(tmp)
        pinned = folder / "verified.7z"
        pinned.write_bytes(raw)
        def member(name):
            return subprocess.check_output(["/usr/bin/tar", "-xOf", pinned, name])
        dll = member("OptiScaler.dll")
        if sha(dll) != DLL:
            raise ValueError("Unexpected OptiScaler DLL")
        config = configure(member("OptiScaler.ini"))
        pinned.unlink()
        (folder / "dxgi.dll").write_bytes(dll)
        (folder / "OptiScaler.ini").write_bytes(config)
        (folder / "manifest.json").write_text(json.dumps(dict(source=RELEASE, dll=DLL,
            ini=sha(config), gameTested=False, installed=False), indent=2))
        folder.rename(output)
    print(output)


def intervals(logs):
    windows = [{"change": 0, "invalidState": 0}]
    for line in logs.splitlines():
        if "Recreating swapchain for Frame Generation change" in line:
            windows.append({"change": len(windows), "invalidState": 0})
        if "[streamline] error: Result::eErrorInvalidState" in line:
            windows[-1]["invalidState"] += 1
        if "[streamline] DLSS-G resources freed" in line:
            windows[-1]["fgReleased"] = True
    return windows


def metal_summary(path):
    # Never sum across layers or treat a missing field as evidence of zero.
    modules, counters, seen = set(), {}, set()
    result = {"samples": 0, "temporalObserved": None, "peakCounts": counters}
    groups = {}
    with path.open() as records:
        for raw in records:
            if not raw.endswith("\n"):
                break
            record = json.loads(raw)
            modules.update(record.get("observedPE", []))
            for field in ("pluginTotals", "streamlineTotals"):
                if isinstance(record.get(field), dict):
                    result[field] = record[field]
            for row in record.get("layers", []):
                layer = row.get("layerID", row["layerIndex"])
                key = (row.get("endMCT"), layer)
                if key[0] is not None and key in seen:
                    continue
                seen.add(key)
                result["samples"] += 1
                if row.get("interpolation", 0) > 0:
                    kind = "interpolationWindows"
                elif row.get("interpolation") == 0 and row.get("temporal", 0) > 0:
                    kind = "temporalOnlyWindows"
                else:
                    kind = None
                if kind:
                    group = (kind, layer, row.get("width"), row.get("height"), row.get("ratioPPMAverage"))
                    groups.setdefault(group, []).append(row)
                for name in ("temporal", "spatial", "interpolation", "scaled", "denoising"):
                    if name in row:
                        counters[name] = max(counters.get(name, 0), row[name])
    result["interpolationWindows"] = []
    result["temporalOnlyWindows"] = []
    for (kind, layer, width, height, ratio), rows in groups.items():
        summary = dict(layer=layer, width=width, height=height, ratioPPMAverage=ratio, windows=len(rows))
        for field in ("presentedMilliFPS", "intervalStdDevUs", "drawableWaitUs", "gpuUs", "wallUs"):
            values = [r[field] for r in rows if field in r]
            if values:
                summary[field] = dict(median=median(values), samples=len(values))
        result[kind].append(summary)
    if "temporal" in counters:
        result["temporalObserved"] = counters["temporal"] > 0
    result["mappedModules"] = sorted(modules)
    return result


def inspect(game, player, opti, metal=None, wine=None):
    # Never infer presented frames from menu flags or a forced support result.
    result = {}
    for name in ("nvngx.dll", "_nvngx.dll", "dxgi.dll", "winmm.dll", "OptiScaler.ini"):
        file = game / name
        if not file.exists():
            result[name] = "absent"
        elif file.is_symlink() or not file.is_file() or file.stat().st_size > 32 << 20:
            result[name] = "unverified"
        else:
            digest = sha(file.read_bytes())
            result[name] = {LEGACY: "legacy Apple x64", DLL: "OptiScaler 308613e"}.get(digest, digest)
    logs = player.read_text(errors="replace")
    result["streamlineErrors"] = sorted(set(re.findall(r"\[streamline\] error: (.{1,110})", logs)))
    result["ffxContexts"] = sorted(set(re.findall(r"\[ffx\] (\w+) Context VRAM", logs)))
    result["swapchainIntervals"] = intervals(logs)
    if metal:
        result["metal"] = metal_summary(metal)
    if wine:
        loads = set()
        for line in wine.read_text(errors="replace").lower().splitlines():
            if ":trace:loaddll:" not in line or "loaded " not in line:
                continue
            for dll in ("nvngx", "_nvngx", "sl.dlss", "sl.dlss_g", "sl.reflex", "sl.pcl"):
                if chr(92) + dll + ".dll" in line:
                    loads.add((line.split(":")[0][:8], dll, "system32" if "system32" in line else "other",
                               "builtin" if "builtin" in line else "native" if "native" in line else "unknown"))
        result["wineLoadsByThread"] = sorted(loads)
    if opti:
        data = opti.read_text(errors="replace")
        result["fgEvaluateSuccessMessages"] = data.count("MetalFX FrameGeneration EvaluateFeature success")
        result["fgEvaluateFailureMessages"] = data.count("MetalFX FrameGeneration EvaluateFeature failed")
        result["ngxCreateResults"] = sorted(set(re.findall(
            r"MetalFX D3D12_CreateFeature result feature (\d+ \([^)]+\): [0-9A-F]+)", data)))
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(required=True, dest="command")
    sub.add_parser("prepare").add_argument("archive", type=Path)
    audit = sub.add_parser("inspect")
    audit.add_argument("game", type=Path)
    audit.add_argument("player", type=Path)
    audit.add_argument("--opti", type=Path)
    audit.add_argument("--metal", type=Path)
    audit.add_argument("--wine", type=Path)
    args = parser.parse_args()
    if args.command == "prepare":
        prepare(args.archive)
    else:
        inspect(args.game, args.player, args.opti, args.metal, args.wine)
