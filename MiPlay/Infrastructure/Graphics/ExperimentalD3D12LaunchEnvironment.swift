import Foundation

/// The game launcher consumes the component's private library path before
/// executing Wine. The helper itself loads its normal system libraries.
nonisolated enum ExperimentalD3D12LaunchEnvironment {
    static func applying(
        component: ExperimentalD3D12ComponentStore.Component,
        to environment: [String: String],
        memorySaving: Bool
    ) -> [String: String] {
        var values = GraphicsLaunchEnvironment.removingInherited(
            from: LSFGLaunchEnvironment.removingInjection(from: environment)
        )
        let bridge = component.directoryURL.appendingPathComponent("moltenvk", isDirectory: true)
        let config = component.directoryURL.appendingPathComponent("config", isDirectory: true)
        let icd = bridge.appendingPathComponent("MoltenVK_icd.json").path
        values["MIPLAY_VKD3D_LIBRARY_PATH"] = bridge.path
        values["VK_DRIVER_FILES"] = icd
        values["VK_ICD_FILENAMES"] = icd
        values["VKD3D_CONFIG_FILE"] = "Z:" + config.appendingPathComponent("vkd3d.conf").path
        // The release enables swapchain upscaling by default on Retina displays.
        // MiPlay leaves render scaling to the game's own graphics settings.
        values["VKD3D_METALFX_SPATIAL"] = "0"
        values["DXVK_CONFIG_FILE"] = "Z:" + config.appendingPathComponent("dxvk.conf").path
        // The pinned VKD3D release requires this on Wine to reliably query
        // the Vulkan driver ID and its device limits.
        values["WINEDEBUG"] = "-all"
        values["MallocSpaceEfficient"] = memorySaving ? "1" : "0"
        let overrides = values["WINEDLLOVERRIDES", default: ""]
        values["WINEDLLOVERRIDES"] = overrides + (overrides.isEmpty ? "" : ";")
            + "d3d12,d3d12core,dxgi,d3d11,d3d10core=n;nvapi64,nvngx=d"
        return values
    }
}
