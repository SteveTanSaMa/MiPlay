import Foundation

nonisolated enum GraphicsLaunchEnvironment {
    enum Runtime {
        case crossOver
        case componentDirectories(URL)

        var componentRuntime: URL? {
            if case .componentDirectories(let root) = self { return root }
            return nil
        }
    }

    static func isControlledKey(_ key: String) -> Bool {
        key.hasPrefix("DXMT_") || key.hasPrefix("DXVK_") || key.hasPrefix("D3DM") ||
            key.hasPrefix("VK_") || key.hasPrefix("VKD3D_") || key.hasPrefix("MVK_") || key.hasPrefix("MIPLAY_VKD3D_") ||
            key == "CX_ACTIVE_GRAPHICS_BACKEND" || key == "CX_APPLEGPTK_LIBD3DSHARED_PATH" ||
            key == "GRAPHICS_BACKEND" || key.hasPrefix("WFDXCOMPAT_") || key == "WINEUSYNC" ||
            key == "WINEDLLPATH" || key == "WINEDLLPATH_PREPEND" || key == "MallocSpaceEfficient"
    }

    static func removingInherited(from environment: [String: String]) -> [String: String] {
        environment.filter { !isControlledKey($0.key) }
    }

    /// Applies only the explicitly selected backend after generic environment
    /// sanitization. GPTK's bridge path is owned by the immutable component.
    static func applying(component: GraphicsComponentStore.Component, vendorExtensions: Bool,
                         useDLSSAdapterDescription: Bool = false, runtime: Runtime = .crossOver,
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
                result["DXMT_RUNTIME_DIR"] = component.directoryURL.path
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
                result["D3DMETAL_UNIXLIB_DIR"] = componentRuntime.appendingPathComponent("lib/wine/x86_64-unix").path
                let vendorRule: String
                if vendorExtensions {
                    result["D3DMETAL_UPSCALER_PROFILE"] = "nvidia"
                    result["D3DM_VENDOR_ID"] = "0x10de"
                    result["D3DM_DEVICE_ID"] = "0x2684"
                    vendorRule = "nvapi,nvapi64,nvngx=b"
                } else {
                    vendorRule = "nvapi,nvapi64,nvngx=d"
                }
                let previous = result["WINEDLLOVERRIDES", default: ""]
                result["WINEDLLOVERRIDES"] = (previous.isEmpty ? "" : previous + ";")
                    + "dxgi,d3d10,d3d10core,d3d11,d3d12=n,b;" + vendorRule
            }
            if vendorExtensions && useDLSSAdapterDescription {
                // GPTK 4.0 beta 3 reports the RTX 4090 PCI IDs with the
                // description "AMD Compatibility Mode" even with MetalFX on.
                result["D3DM_DEVICE_DESCRIPTION"] = "NVIDIA GeForce RTX 4090"
            }
        }
        if !vendorExtensions && !(component.backend == .gptk && componentRuntime != nil) {
            // Also blocks legacy DXMT NV DLLs without original .bak files;
            // disabling the option must not load an older component by accident.
            let overrides = result["WINEDLLOVERRIDES", default: ""]
            result["WINEDLLOVERRIDES"] = overrides + (overrides.isEmpty ? "" : ";") + "nvapi64,nvngx=d"
        }
        return result
    }
}
