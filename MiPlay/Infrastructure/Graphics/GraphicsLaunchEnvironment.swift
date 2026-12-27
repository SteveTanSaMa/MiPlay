import Foundation

nonisolated enum GraphicsLaunchEnvironment {
    enum Runtime {
        case crossOver
        case componentDirectories(URL)
        case arm64ComponentDirectories(URL)
        case metalSharp(URL, useFEX: Bool)

        var componentRuntime: URL? {
            switch self {
            case .crossOver: return nil
            case .componentDirectories(let root), .arm64ComponentDirectories(let root), .metalSharp(let root, _): return root
            }
        }

        var isARM64: Bool {
            switch self {
            case .arm64ComponentDirectories, .metalSharp: return true
            default: return false
            }
        }
    }

    // Wine sets WINELOADERNOEXEC internally across its own exec. Inheriting
    // this flag skips the signed loader's first exec (and its 4K page request).
    // Keep this list in sync with GameLauncher's LaunchServices cleanup.
    static let inheritedLoaderKeys: Set<String> = [
        "WINELOADERNOEXEC", "WINE_4K_PAGES", "WINE_LINUXHOST", "CX_ALT_LOADER_SOCKET",
        "CX_X86_EMULATOR", "CX_GRAPHICS_BACKEND", "ACTIVE_GRAPHICS_BACKEND"
    ]

    static func isControlledKey(_ key: String) -> Bool {
        key.hasPrefix("DXMT_") || key.hasPrefix("DXVK_") || key.hasPrefix("D3DM") ||
            key.hasPrefix("VK_") || key.hasPrefix("VKD3D_") || key.hasPrefix("MVK_") || key.hasPrefix("MIPLAY_VKD3D_") ||
            key == "CX_ACTIVE_GRAPHICS_BACKEND" || key == "CX_APPLEGPTK_LIBD3DSHARED_PATH" ||
            key == "GRAPHICS_BACKEND" || key.hasPrefix("WFDXCOMPAT_") || key == "WINEUSYNC" ||
            key == "WINEDLLPATH" || key == "WINEDLLPATH_PREPEND" || key == "MallocSpaceEfficient"
    }

    static func removingInherited(from environment: [String: String]) -> [String: String] {
        environment.filter {
            !isControlledKey($0.key) && !inheritedLoaderKeys.contains($0.key) && $0.key != "METALSHARP_CROSSARCHITECTURE"
        }
    }

    /// Applies only the explicitly selected backend after generic environment
    /// sanitization. GPTK's bridge path is owned by the immutable component.
    static func applying(component: GraphicsComponentStore.Component, vendorExtensions: Bool,
                         useDLSSAdapterDescription: Bool = false, runtime: Runtime = .crossOver,
                         useRTX5090: Bool = false, includeNGXAlias: Bool = false,
                         rendererRuntimeDirectory: URL? = nil,
                         to environment: [String: String]) -> [String: String] {
        var result = environment
        let componentRuntime = runtime.componentRuntime
        switch component.backend {
        case .dxmt:
            result = result.filter { !$0.key.hasPrefix("D3DM") && $0.key != "CX_APPLEGPTK_LIBD3DSHARED_PATH" }
            result["CX_ACTIVE_GRAPHICS_BACKEND"] = "dxmt"
            result["DXMT_ENABLE_NVEXT"] = vendorExtensions ? "1" : "0"
            if componentRuntime != nil {
                result["GRAPHICS_BACKEND"] = "dxmt"
                result["DXMT_RUNTIME_DIR"] = rendererRuntimeDirectory?.path ?? component.directoryURL.path
                let overrides = result["WINEDLLOVERRIDES", default: ""]
                result["WINEDLLOVERRIDES"] = overrides + (overrides.isEmpty ? "" : ";")
                    + "dxgi,d3d10,d3d10core,d3d11,d3d12,winemetal=b"
            }
        case .gptk:
            result = result.filter { !$0.key.hasPrefix("DXMT_") && !$0.key.hasPrefix("DXVK_") }
            result["CX_ACTIVE_GRAPHICS_BACKEND"] = "d3dmetal"
            result["CX_APPLEGPTK_LIBD3DSHARED_PATH"] = component.directoryURL.appendingPathComponent("external/libd3dshared.dylib").path
            result["D3DM_ENABLE_METALFX"] = vendorExtensions ? "1" : "0"
            if let componentRuntime {
                // The loader reads the Apple PE modules from the component and the
                // Unix-side nvngx.so alias from the isolated runtime deployment.
                result["GRAPHICS_BACKEND"] = "d3dmetal"
                result["D3DMETAL_RUNTIME_DIR"] = component.directoryURL.path
                let unixArchitecture = runtime.isARM64 ? "aarch64-unix" : "x86_64-unix"
                result["D3DMETAL_UNIXLIB_DIR"] = componentRuntime.appendingPathComponent("lib/wine/\(unixArchitecture)").path
                let vendorRule: String
                if vendorExtensions {
                    result["D3DMETAL_UPSCALER_PROFILE"] = "nvidia"
                    result["D3DM_VENDOR_ID"] = "0x10de"
                    result["D3DM_DEVICE_ID"] = useRTX5090 ? "0x2b85" : "0x2684"
                    // Temporarily disabled while restoring the baseline DLSS
                    // Super Resolution path: do not activate the signature
                    // redirect until the black-scene regression is isolated.
                    vendorRule = includeNGXAlias ? "nvapi,nvapi64,nvngx,_nvngx=b" : "nvapi,nvapi64,nvngx=b"
                } else {
                    vendorRule = "nvapi,nvapi64,nvngx=d"
                }
                let previous = result["WINEDLLOVERRIDES", default: ""]
                // MetalSharp routes DXGI and Direct3D through find_builtin_dll,
                // including its ARM64EC D3D11 frontend. Native-first can keep a
                // local DLL before that route is consulted. Other distributions
                // still use their staged native GPTK modules.
                let order = if case .metalSharp = runtime { "b,n" } else { "n,b" }
                result["WINEDLLOVERRIDES"] = (previous.isEmpty ? "" : previous + ";")
                    + "dxgi,d3d10,d3d10core,d3d11,d3d12=" + order + ";" + vendorRule
            }
            if vendorExtensions && useDLSSAdapterDescription {
                // This override was added for GPTK 4.0 beta 3, which reported
                // the RTX 4090 as "AMD Compatibility Mode" even with MetalFX on.
                // Keep the game-facing description stable until a later GPTK
                // build is checked against this compatibility path.
                result["D3DM_DEVICE_DESCRIPTION"] = useRTX5090 ? "NVIDIA GeForce RTX 5090" : "NVIDIA GeForce RTX 4090"
            }
        }
        if !vendorExtensions && !(component.backend == .gptk && componentRuntime != nil) {
            // Also blocks legacy DXMT NV DLLs without original .bak files;
            // disabling the option must not load an older component by accident.
            let overrides = result["WINEDLLOVERRIDES", default: ""]
            result["WINEDLLOVERRIDES"] = overrides + (overrides.isEmpty ? "" : ";") + "nvapi64,nvngx=d"
        }
        if case .metalSharp(_, let useFEX) = runtime {
            // Its loader locates both the translator and the renderer. CrossOver
            // variables cannot select its emulator, even on the same GPTK build.
            for key in inheritedLoaderKeys { result.removeValue(forKey: key) }
            for key in ["D3DMETAL_RUNTIME_DIR", "D3DMETAL_UNIXLIB_DIR", "CX_APPLEGPTK_LIBD3DSHARED_PATH",
                        "DXMT_RUNTIME_DIR", "WFDXCOMPAT_RUNTIME_DIR"] {
                result.removeValue(forKey: key)
            }
            result["METALSHARP_CROSSARCHITECTURE"] = useFEX ? "0" : "1"
        }
        return result
    }
}
