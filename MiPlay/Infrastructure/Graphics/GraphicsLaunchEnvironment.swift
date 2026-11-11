import Foundation

nonisolated enum GraphicsLaunchEnvironment {
    static func isControlledKey(_ key: String) -> Bool {
        key.hasPrefix("DXMT_") || key.hasPrefix("DXVK_") || key.hasPrefix("D3DM") ||
            key == "CX_ACTIVE_GRAPHICS_BACKEND" || key == "CX_APPLEGPTK_LIBD3DSHARED_PATH" || key == "WINEDLLPATH" || key == "WINEDLLPATH_PREPEND"
    }

    static func removingInherited(from environment: [String: String]) -> [String: String] {
        environment.filter { !isControlledKey($0.key) }
    }

    /// Applies only the explicitly selected backend after generic environment
    /// sanitization. GPTK's bridge path is owned by the immutable component.
    static func applying(component: GraphicsComponentStore.Component, vendorExtensions: Bool,
                         to environment: [String: String]) -> [String: String] {
        var result = environment
        switch component.backend {
        case .dxmt:
            result = result.filter { !$0.key.hasPrefix("D3DM") && $0.key != "CX_APPLEGPTK_LIBD3DSHARED_PATH" }
            result["CX_ACTIVE_GRAPHICS_BACKEND"] = "dxmt"
            result["DXMT_ENABLE_NVEXT"] = vendorExtensions ? "1" : "0"
        case .gptk:
            result = result.filter { !$0.key.hasPrefix("DXMT_") && !$0.key.hasPrefix("DXVK_") }
            result["CX_ACTIVE_GRAPHICS_BACKEND"] = "d3dmetal"
            result["CX_APPLEGPTK_LIBD3DSHARED_PATH"] = component.directoryURL.appendingPathComponent("external/libd3dshared.dylib").path
            result["D3DM_ENABLE_METALFX"] = vendorExtensions ? "1" : "0"
        }
        if !vendorExtensions {
            // Also blocks legacy DXMT NV DLLs without original .bak files;
            // disabling the option must not load an older component by accident.
            let overrides = result["WINEDLLOVERRIDES", default: ""]
            result["WINEDLLOVERRIDES"] = overrides + (overrides.isEmpty ? "" : ";") + "nvapi64,nvngx=d"
        }
        return result
    }
}
