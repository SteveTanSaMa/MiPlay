# NGX signer compatibility (Streamline DLSS)

NVIDIA Streamline only loads an NGX core that carries an NVIDIA Authenticode
signature. Apple's `nvngx-on-metalfx.dll` (deployed as `system32\nvngx.dll`)
is signed by Apple, not NVIDIA, so Streamline games log
`failed to load NGXCore` and never offer DLSS Frame Generation (or Streamline
DLSS in some games).

This patch, adapted from Bridgeplay/NotProton's `ngx-signer-patch`, wraps
`CryptQueryObject` (crypt32) and `WinVerifyTrust` (wintrust). When
`NOTPROTON_NGX_SIGNER` is set, a signature check of `nvngx.dll` /
`_nvngx.dll` in the system directory **or next to the game executable** is
answered from an NVIDIA-signed module next to the current game executable
(`sl.interposer.dll`, `sl.common.dll`, or `nvngx_dlss.dll`). No other path is
changed. The app-directory case matters for Streamline games such as ZZZ:
its loader prints `NGXCore not found next to the application`.

MiPlay deploys the rebuilt `crypt32.dll` and `wintrust.dll` into the game
runtime, injects `nvngx.dll`/`_nvngx.dll` next to the game executable for GPTK
vendor-extension launches, and sets `NOTPROTON_NGX_SIGNER=1`.
`WINEDLLOVERRIDES` is not involved; the patched DLLs simply forward every
other verification normally.

## Verification

A synthetic `WinVerifyTrust` probe against a cloned prefix returned
`0x800b0100` (no signature) normally and `0x00000000` with
`NOTPROTON_NGX_SIGNER=1`, proving the redirect. Real-game DLSS Frame
Generation still needs confirmation in ZZZ.

## Build

```sh
Tools/WineNGXSigner/build_wineforge_signer.sh
```

The script uses the pinned WineForge 0.6.0.9 source, applies
`wineforge-ngx-signer.patch`, builds the two x86_64 Windows DLLs, strips
debug data, and copies them to
`RuntimeAssets/wine-ngx-signer/wineforge-11.22-0.6.0.9/`.

## License

The Wine portions are LGPL-2.1-or-later. The signer redirect idea and
reference implementation come from Bridgeplay/NotProton; keep attribution
when redistributing.