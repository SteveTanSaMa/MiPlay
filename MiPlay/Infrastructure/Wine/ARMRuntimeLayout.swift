import Darwin
import Foundation

/// Paths as seen by the ARM loader. Wine 11.22 consumes staged files in lib.
/// MetalSharp 16 resolves its own GPTK and Mullion next to its signed Wine tree.
nonisolated struct ARMRuntimeLayout: Sendable {
    let root: URL
    let metalSharp: Bool

    var wine: URL { root.appendingPathComponent("lib/wine", isDirectory: true) }
    var gptk: URL {
        root.appendingPathComponent(metalSharp ? "share/metalsharp/runtime/d3dmetal-gptk4-beta4" : "lib", isDirectory: true)
    }
    var dxmt: URL { metalSharp ? root.appendingPathComponent("lib/mullion", isDirectory: true) : wine }

    var crossArchitecture: URL { gptk.appendingPathComponent("external/CrossArchitecture.framework/Versions/A/CrossArchitecture") }
    var crossBridge: URL { gptk.appendingPathComponent("wine/aarch64-unix/libcrossarchitecture.so") }
    var fexBridge: URL { wine.appendingPathComponent("aarch64-unix/libarm64ecfex.so") }
    var d3dMetal: URL { gptk.appendingPathComponent("external/D3DMetal.framework/Versions/A/D3DMetal") }
    var d3dShared: URL { gptk.appendingPathComponent("external/libd3dshared.dylib") }
    var wineMetal: URL { dxmt.appendingPathComponent("aarch64-unix/winemetal.so") }

    /// Match the pinned MetalSharp distribution, including the DXGI and D3D11
    /// bridges used by the game in addition to the loader's D3D12 preflight.
    func embeddedComponent(for backend: GraphicsBackend) throws -> GraphicsComponentStore.Component {
        guard metalSharp || backend == .gptk else { throw GraphicsComponentStore.Failure.invalid("MetalSharp") }
        let directory: URL
        let name: String
        let required: [URL]
        switch backend {
        case .gptk:
            directory = gptk
            name = metalSharp ? "MetalSharp 16 · GPTK 4.0 beta 4" : "CrossOver Wine 11.23 · GPTK 4.0 beta 4"
            required = [d3dMetal, d3dShared,
                        gptk.appendingPathComponent("wine/aarch64-windows/dxgi.dll"),
                        gptk.appendingPathComponent("wine/aarch64-windows/d3d11.dll"),
                        gptk.appendingPathComponent("wine/aarch64-windows/d3d12.dll")]
        case .dxmt:
            directory = dxmt
            name = "MetalSharp 16 · Mullion (DXMT)"
            required = [wineMetal, dxmt.appendingPathComponent("aarch64-windows/dxgi.dll"),
                        dxmt.appendingPathComponent("aarch64-windows/d3d11.dll")]
        }
        let base = directory.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        guard base.hasPrefix(root.resolvingSymlinksInPath().standardizedFileURL.path + "/") else {
            throw GraphicsComponentStore.Failure.invalid(name)
        }
        for file in required {
            let path = file.resolvingSymlinksInPath().standardizedFileURL.path
            var info = stat()
            guard path.hasPrefix(base), stat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_size > 0, access(path, R_OK) == 0 else {
                throw GraphicsComponentStore.Failure.invalid("\(name) · \(file.lastPathComponent)")
            }
        }
        if backend == .gptk {
            // All three aliases in v16.0 point to the same Apple image.
            // Even an in-tree symlink to a different library is not valid.
            let shared = d3dShared.resolvingSymlinksInPath().standardizedFileURL.path
            for alias in ["dxgi.so", "d3d11.so", "d3d12.so"] {
                let file = gptk.appendingPathComponent("wine/aarch64-unix/" + alias)
                guard file.resolvingSymlinksInPath().standardizedFileURL.path == shared,
                      access(file.path, R_OK) == 0 else {
                    throw GraphicsComponentStore.Failure.invalid("\(name) · \(alias)")
                }
            }
        }
        return .init(backend: backend, id: (metalSharp ? "metalsharp-16-arm64-" : "cxpreview-1123-arm64-") + backend.rawValue,
                     displayName: name, directoryURL: directory)
    }
}
