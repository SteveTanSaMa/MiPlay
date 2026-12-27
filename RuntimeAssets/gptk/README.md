# Bundled GPTK / D3DMetal seed

This directory is MiPlay's bundled seed for the GPTK graphics backend.

- Source image: `Game_Porting_Toolkit_4.0_beta_4.dmg` from Apple Developer Downloads.
- Inner image: `Evaluation environment for Windows games 4.0 beta 4.dmg`.
- Payload: Apple's complete `D3DMetal.framework`, `libd3dshared.dylib`, and the x86_64 Wine DLLs and Unix bridge links used by MiPlay's current x86_64 Wine runtime.
- The original Apple `Read Me.rtf`, `License.rtf`, and `Acknowledgements.rtf` are included.
- The beta 4 framework identifies itself as `4.0b4`; its Apple code signature was verified before copying.

The experimental ARM Wine option in MiPlay uses the bundled ARM64 Wine files and CrossArchitecture.framework for both GPTK and DXMT. The x86_64 Wine environment stays separate.

For x86_64 Wine, the seed is imported only when the user has not selected a GPTK version. An explicitly imported version always takes precedence. Apple licenses the GPTK software for evaluation and permits distribution only for non-commercial purposes under its license; retain the included license and acknowledgements when distributing the app.

To refresh the seed, take the x86_64 payload and Apple notices from the inner Evaluation environment DMG of a newer Apple GPTK release, preserving the framework's code signature.
