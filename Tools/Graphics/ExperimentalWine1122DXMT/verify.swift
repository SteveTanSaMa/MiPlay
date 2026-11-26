import Foundation

// Standalone verification links the production store, archive parser and
// deployment. The only child executables permitted are archive tools/codesign.
final class ProcessManager: @unchecked Sendable {
    func launchAndWait(executablePath: String, arguments: [String], timeout: TimeInterval) async throws -> String {
        precondition(["/usr/bin/tar", "/usr/bin/unzip", "/usr/bin/codesign"].contains(executablePath))
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CheckFailure.failed("\(executablePath): \(String(decoding: data, as: UTF8.self))") }
        return String(decoding: data, as: UTF8.self)
    }
}
nonisolated enum L10n {
    static func text(_ value: String, _ arguments: CVarArg...) -> String {
        arguments.isEmpty ? value : String(format: value, arguments: arguments)
    }
}
nonisolated enum DXMTReleaseFailure: Error { case invalid(String) }
nonisolated enum CheckFailure: Error { case failed(String) }

@main struct Verification {
    static func main() async throws {
        guard [4, 6].contains(CommandLine.arguments.count) else {
            throw CheckFailure.failed("usage: verify <extracted-wine-root> <pinned-dxmt.zip> <new-output-directory> [pinned-vkd3d.tar.zst pinned-moltenvk.tar.zst]")
        }
        let fm = FileManager.default
        let wine = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
        let archive = URL(fileURLWithPath: CommandLine.arguments[2])
        let requestedOutput = URL(fileURLWithPath: CommandLine.arguments[3])
        let output = requestedOutput.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(requestedOutput.lastPathComponent)
        guard (output.path.hasPrefix("/private/tmp/") || output.path.hasPrefix("/tmp/")), !fm.fileExists(atPath: output.path) else { throw CheckFailure.failed("output must be a new directory under /tmp") }
        try fm.createDirectory(at: output, withIntermediateDirectories: false)
        let runtime = output.appendingPathComponent("generation/runtime")
        let prefix = output.appendingPathComponent("generation/prefix")
        for relative in ["lib/wine/aarch64-unix", "lib/wine/aarch64-windows"] {
            try fm.createDirectory(at: runtime.appendingPathComponent(relative), withIntermediateDirectories: true)
        }
        let system32 = prefix.appendingPathComponent("drive_c/windows/system32")
        try fm.createDirectory(at: system32, withIntermediateDirectories: true)
        for name in ["ntdll.so", "winemac.so"] {
            let relative = "lib/wine/aarch64-unix/" + name
            try fm.copyItem(at: wine.appendingPathComponent(relative), to: runtime.appendingPathComponent(relative))
        }
        let frontends = ["d3d10core.dll", "d3d11.dll", "dxgi.dll"]
        for name in frontends {
            let relative = "lib/wine/aarch64-windows/" + name
            try fm.copyItem(at: wine.appendingPathComponent(relative), to: runtime.appendingPathComponent(relative))
            try fm.createSymbolicLink(at: system32.appendingPathComponent(name), withDestinationURL: runtime.appendingPathComponent(relative))
        }
        let marker: [String: Any] = ["schema": 1, "tag": "wine-11-22-alpha1", "gameID": "isolated-test", "runtimePath": runtime.path]
        try JSONSerialization.data(withJSONObject: marker).write(to: prefix.appendingPathComponent(".miplay-experimental-prefix.json"))
        let support = output.appendingPathComponent("support")
        let stableSelection = support.appendingPathComponent("Graphics/dxmt/current.json")
        try fm.createDirectory(at: stableSelection.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("stable-selection-sentinel".utf8).write(to: stableSelection)
        let store = ExperimentalDXMTComponentStore(supportDirectory: support)
        let component = try await store.prepareDXMT(archiveURL: archive)
        try ExperimentalDXMTComponentStore.validate(component)
        let original = try inventory(runtime, prefix)
        let staged = try ExperimentalDXMTDeployment.stage(component: component, runtimeRootURL: runtime, prefixURL: prefix)
        try check(staged.stagedFileCount == 9, "expected nine deployment operations")
        try check(ExperimentalDXMTDeployment.hasPendingRecovery(prefixURL: prefix), "journal must survive staging")
        for entry in ExperimentalDXMTComponentStore.entries where entry.path.hasSuffix(".so") || !entry.path.contains("/nv") {
            try check(try Data(contentsOf: runtime.appendingPathComponent("lib/wine/" + entry.path)) == Data(contentsOf: component.directoryURL.appendingPathComponent(entry.path)), "staged component bytes")
        }
        for name in frontends {
            try check(try Data(contentsOf: system32.appendingPathComponent(name)) == Data(contentsOf: wine.appendingPathComponent("lib/wine/aarch64-windows/" + name)), "prefix builtin bytes")
        }
        try ExperimentalDXMTDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)
        try ExperimentalDXMTDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)
        try check(try inventory(runtime, prefix) == original, "all original files and symlinks must restore")
        _ = try ExperimentalDXMTDeployment.stage(component: component, runtimeRootURL: runtime, prefixURL: prefix)
        let backup = prefix.appendingPathComponent(ExperimentalDXMTDeployment.journalName + "/original/windows/d3d11.dll")
        let originalBackup = try Data(contentsOf: backup)
        try Data("corrupt".utf8).write(to: backup)
        let stagedBytes = try Data(contentsOf: runtime.appendingPathComponent("lib/wine/aarch64-windows/d3d11.dll"))
        try expectFailure { try ExperimentalDXMTDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix) }
        try check(try Data(contentsOf: runtime.appendingPathComponent("lib/wine/aarch64-windows/d3d11.dll")) == stagedBytes, "bad backup must block before restoring anything")
        try originalBackup.write(to: backup)
        try ExperimentalDXMTDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)
        try check(try inventory(runtime, prefix) == original, "repaired backup recovery")
        let markerURL = prefix.appendingPathComponent(".miplay-experimental-prefix.json")
        let markerBytes = try Data(contentsOf: markerURL)
        try fm.removeItem(at: markerURL)
        try expectFailure { _ = try ExperimentalDXMTDeployment.stage(component: component, runtimeRootURL: runtime, prefixURL: prefix) }
        try markerBytes.write(to: markerURL)
        let mixed = runtime.appendingPathComponent("lib/wine/x86_64-unix")
        try fm.createDirectory(at: mixed, withIntermediateDirectories: false)
        try expectFailure { _ = try ExperimentalDXMTDeployment.stage(component: component, runtimeRootURL: runtime, prefixURL: prefix) }
        try fm.removeItem(at: mixed)
        let pinnedFile = component.directoryURL.appendingPathComponent("aarch64-windows/d3d11.dll")
        let pinnedBytes = try Data(contentsOf: pinnedFile)
        try Data("ordinary-x64-or-corrupt".utf8).write(to: pinnedFile)
        try expectFailure { try ExperimentalDXMTComponentStore.validate(component) }
        try pinnedBytes.write(to: pinnedFile)
        try check(try Data(contentsOf: stableSelection) == Data("stable-selection-sentinel".utf8), "stable selection untouched")
        try check(try inventory(runtime, prefix) == original, "failed deployment left no mutations")
        var report: [String: Any] = ["passed": true, "component": component.displayName, "pinned_zip_sha256": ExperimentalDXMTComponentStore.archiveSHA256,
            "checks": ["publisher SHA and size", "safe ZIP/tar selected extraction", "ARM64X metadata", "ARM64 Mach-O", "upstream codesign strict", "nine deployment operations", "prefix builtin preservation", "idempotent exact recovery including symlinks", "corrupt backup fail-closed", "unmarked prefix rejected", "mixed x64 runtime rejected", "component corruption rejected", "stable selection unchanged"], "wine_processes_started": 0]
        if CommandLine.arguments.count == 6 {
            let vkd3d = try await ExperimentalD3D12ComponentStore(supportDirectory: support).prepareVKD3D(
                vkd3dArchiveURL: URL(fileURLWithPath: CommandLine.arguments[4]),
                moltenVKArchiveURL: URL(fileURLWithPath: CommandLine.arguments[5]))
            report["vkd3d_checks"] = try verifyD3D12(vkd3d, dxmt: component, runtime: runtime, prefix: prefix, system32: system32)
            try check(try Data(contentsOf: stableSelection) == Data("stable-selection-sentinel".utf8), "stable selection touched by VKD3D")
        }
        let reportData = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        try reportData.write(to: output.appendingPathComponent("verification.json"))
        print(String(decoding: reportData, as: UTF8.self))
    }

    static func verifyD3D12(
        _ vkd3d: ExperimentalD3D12ComponentStore.Component,
        dxmt: ExperimentalDXMTComponentStore.Component,
        runtime: URL,
        prefix: URL,
        system32: URL
    ) throws -> [String] {
        try Data("original core".utf8).write(to: system32.appendingPathComponent("d3d12core.dll"))
        let original = try inventory(runtime, prefix)
        _ = try ExperimentalDXMTDeployment.stage(component: dxmt, runtimeRootURL: runtime, prefixURL: prefix)
        let staged = try ExperimentalDXMTDeployment.stage(component: vkd3d, runtimeRootURL: runtime, prefixURL: prefix)
        try check(staged.stagedFileCount == 5, "expected five prefix-only VKD3D operations")
        for path in ["aarch64-windows/d3d12.dll", "aarch64-windows/d3d12core.dll",
                     "x86_64-windows/d3d11.dll", "x86_64-windows/d3d10core.dll", "x86_64-windows/dxgi.dll"] {
            let source = vkd3d.directoryURL.appendingPathComponent(path)
            try check(try Data(contentsOf: system32.appendingPathComponent(source.lastPathComponent)) == Data(contentsOf: source),
                      "VKD3D prefix module bytes")
        }
        let deployed = try inventory(runtime, prefix)
        try check(deployed.filter { $0.key.hasPrefix("runtime/") } == original.filter { $0.key.hasPrefix("runtime/") },
                  "VKD3D must restore DXMT first and leave runtime untouched")
        let backup = prefix.appendingPathComponent(ExperimentalDXMTDeployment.journalName + "/original/prefix/d3d12core.dll")
        let data = try Data(contentsOf: backup)
        try Data("corrupt backup".utf8).write(to: backup)
        let damaged = try inventory(runtime, prefix)
        try expectFailure { try ExperimentalDXMTDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix) }
        try check(try inventory(runtime, prefix) == damaged, "invalid VKD3D backup must block restoration before changes")
        try data.write(to: backup)
        _ = try ExperimentalDXMTDeployment.stage(component: dxmt, runtimeRootURL: runtime, prefixURL: prefix)
        try ExperimentalDXMTDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)
        try ExperimentalDXMTDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)
        try check(try inventory(runtime, prefix) == original, "switching back to DXMT must restore all original files and symlinks")
        return ["five exact native DLLs", "prefix only", "old DXMT journal read", "corrupt backup fail-closed",
                "cross-backend recovery in both directions", "exact original restoration including absent DLL"]
    }
    static func check(_ condition: Bool, _ message: String) throws { if !condition { throw CheckFailure.failed(message) } }
    static func expectFailure(_ operation: () throws -> Void) throws {
        do { try operation() } catch { return }
        throw CheckFailure.failed("expected rejection")
    }
    static func inventory(_ runtime: URL, _ prefix: URL) throws -> [String: String] {
        var values: [String: String] = [:]
        for root in [runtime, prefix] {
            let items = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey])!
            while let file = items.nextObject() as? URL {
                let key = root.lastPathComponent + "/" + String(file.path.dropFirst(root.path.count + 1))
                let metadata = try file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
                if metadata.isSymbolicLink == true { values[key] = "link:" + (try FileManager.default.destinationOfSymbolicLink(atPath: file.path)) }
                else if metadata.isRegularFile == true { values[key] = ExperimentalDXMTComponentStore.digest(try Data(contentsOf: file)) }
            }
        }
        return values
    }
}
