import Foundation

/// An ARM64 session must never inherit the stable x86_64 injection plan.
nonisolated enum ExperimentalDXMTLaunchEnvironment {
    static func applying(to environment: [String: String], memorySaving: Bool) -> [String: String] {
        var values = GraphicsLaunchEnvironment.removingInherited(
            from: LSFGLaunchEnvironment.removingInjection(from: environment)
        )
        // libmalloc reads this at process startup. Pass both states explicitly so
        // LaunchServices cannot reintroduce an inherited value on an opt-out.
        values["MallocSpaceEfficient"] = memorySaving ? "1" : "0"
        values["CX_ACTIVE_GRAPHICS_BACKEND"] = "dxmt"
        values["DXMT_ENABLE_NVEXT"] = "0"
        let overrides = values["WINEDLLOVERRIDES", default: ""]
        values["WINEDLLOVERRIDES"] = overrides + (overrides.isEmpty ? "" : ";") + "nvapi64,nvngx=d"
        return values
    }
}
