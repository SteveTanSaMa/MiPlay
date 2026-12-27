# Wine 11.22 ARM64 DXMT experiment

This path uses `ExperimentalDXMTComponentStore` and the shared
`ExperimentalDXMTDeployment` journal in each private ARM64 generation.
GPTK, LSFG and the stable Wine driver replacements are unsupported here. Existing
prefixes and stable `Graphics/*/current.json` selections are never imported.

The Wine 11.22 archive has native ARM64 Mach-O loader, ntdll, winemac and FEX
bridges. Its normal Wine frontend stubs are AArch64 PE; it has no bundled DXMT.
The matching YAAGL DXMT package's `aarch64-windows` DLLs are **ARM64X**: their
outer PE Machine is AMD64 (`0x8664`), with `.hexpthk`, `.a64xrm` and CHPE load
configuration metadata. The name or PE machine alone is insufficient to decide
compatibility. Its `aarch64-unix/winemetal.so` is thin ARM64 Mach-O, with an
upstream linker ad hoc signature that passes `codesign --verify --strict`.
The experiment preserves that signature and pins every file's original bytes.

## Pinned primary sources

Verified 2026-11-21 against YAAGL source commit
[`780ef1a12dc52432c6f86f0247c0991a724003c7`](https://github.com/yaagl/yet-another-anime-game-launcher/tree/780ef1a12dc52432c6f86f0247c0991a724003c7).

- [Wine release](https://github.com/yaagl/anime-game-wine/releases/tag/wine-11-22-alpha1):
  `wine-11.22-alpha-1-arm64.tar.xz`, 106382964 bytes,
  SHA-256 `45480533a1b4bb7cbf6d1dc2ae05dee4546b2e655dd064b661621c3efd506ba1`.
- [YAAGL's DXMT package selection and ARM64→aarch64 mapping](https://github.com/yaagl/yet-another-anime-game-launcher/blob/780ef1a12dc52432c6f86f0247c0991a724003c7/src/downloadable-resource.ts#L139).
- [YAAGL's runtime DLL and bridge deployment](https://github.com/yaagl/yet-another-anime-game-launcher/blob/780ef1a12dc52432c6f86f0247c0991a724003c7/src/clients/mhy/patch.ts#L69).
- [Paired DXMT release](https://github.com/yaagl/anime-game-wine/releases/tag/dxmt-654f547):
  `dxmt-654f547ffab4e0c395ee368aad52bb4586b04576.zip`, 32603639 bytes,
  SHA-256 `fbc0721fb72ebafd2bad0dbdd3d13a52056fd10c4a9a699cee2689363823255b`.
  Release provenance points to the upstream 3Shain/dxmt action build.

The separately published DXMT v0.80 builtin package has only an x86_64 Unix
bridge and cannot replace this paired ARM64 package. No general “latest DXMT”
selection or automatic ABI override is accepted by the experimental store.

## Store and deployment contract

`ExperimentalDXMTComponentStore(supportDirectory:)` stores its pinned snapshot
under `Experimental/Wine1122ARM64/Graphics/DXMT/<commit>`. Its `component.json`
contains source URL, archive SHA, layout, and all seven file hashes/sizes.
`prepareDXMT()` fetches the fixed package. `prepareDXMT(archiveURL:)` accepts an
offline copy with the same exact archive hash; `prepareDXMT(sourceDirectory:)`
accepts an extracted package only if every pinned file matches. Nothing updates
the stable graphics selection.

The downloader verifies ZIP size/SHA, permits one exact tar member, audits the
tar listing for paths, types, duplicates and bounds, then extracts only the
seven ARM64 package files into temporary staging. No archive script runs.

Deployment requires sibling `runtime` and `prefix` directories and the private
`.miplay-experimental-prefix.json` owner marker from experimental environment
storage. It checks the exact paired Wine `ntdll.so` and `winemac.so` digests,
rejects x86_64 runtime module directories, and performs nine writes: four runtime
DLLs, native winemetal, three original builtin prefix stubs and prefix winemetal.
Vendor extension DLLs are retained in the component snapshot but not deployed.

Recovery uses only `.miplay-arm64-dxmt-deployment`. It snapshots every desired
and original file before publishing the journal, validates all backups before
restoration, preserves original symlinks and atomically retires the journal.
Call recovery only after the Wine session has ended and while owning that
generation's lease. A missing or damaged backup stops recovery with the journal
intact. No stable journal is consumed.

Journal schema 1 preserves the nine DXMT destinations. Schema 2 records the
five VKD3D destinations under that same prefix's `drive_c/windows/system32`.
A renderer switch restores the previous entry set before installing the
selected renderer. VKD3D uses the matching MoltenVK in its component directory.

## Read-only binary and isolated file verification

The following verification never starts Wine or a game. The first argument must
be an already verified, safely extracted original Wine archive, not a live
runtime. The third argument is a new private directory under `/tmp`.

```sh
Tools/Graphics/ExperimentalWine1122DXMT/verify.sh \
  /tmp/extracted-original-wine \
  /tmp/dxmt-654f547ffab4e0c395ee368aad52bb4586b04576.zip \
  /tmp/new-arm64-dxmt-verification
```

The executable compiles the production store, archive parser and deployment,
then tests actual pinned package import, deployment, byte/symlink restoration,
idempotent recovery, backup corruption rejection, owner/architecture guards and
stable-selection preservation. `verification.json` records the result. Only
`unzip`, `tar` and `codesign` are permitted as child executables in this fixture.
Append the local `vkd3d-proton-v6.0-arm64.tar.zst` and
`moltenvk-v6.0-universal.tar.zst` paths to exercise DXMT → VKD3D → DXMT
recovery with both journal schemas and the actual pinned components.
This verifies packaging and file safety; runtime graphics compatibility still
requires a separately authorized isolated Wine/D3D11 smoke and game test.
