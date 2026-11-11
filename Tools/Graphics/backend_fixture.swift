import Darwin
import Foundation

/// Compile with the production GraphicsBackend, GraphicsComponentStore,
/// GraphicsRuntimeDeployment and GraphicsLaunchEnvironment source files.
/// All writable paths are derived from an existing marked synthetic /tmp root.
@main
struct BackendFixture {
    private struct Output: Encodable {
        let action: String
        let backend: String?
        let componentID: String?
        let componentDirectory: String?
        let stagedFileCount: Int?
        let vendorExtensionsReady: Bool?
        let environment: [String: String]
    }

    private enum Failure: Error, LocalizedError {
        case invalid(String)
        var errorDescription: String? {
            switch self { case .invalid(let reason): return reason }
        }
    }

    static func main() async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            guard arguments.count >= 2, ["stage", "recover"].contains(arguments[0]) else {
                throw Failure.invalid("usage: backend_fixture stage|recover OWNED_ROOT [dxmt|gptk] [SOURCE_DIRECTORY]")
            }
            let root = URL(fileURLWithPath: arguments[1], isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
            let temporary = URL(fileURLWithPath: "/tmp", isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
            guard root.path.hasPrefix(temporary.path + "/") else { throw Failure.invalid("root must stay below /tmp") }
            let marker = root.appendingPathComponent(".miplay-graphics-synthetic-root")
            let markerValues = try marker.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard markerValues.isRegularFile == true, markerValues.isSymbolicLink != true,
                  try String(contentsOf: marker, encoding: .utf8) == "Owned synthetic graphics test only.\n" else {
                throw Failure.invalid("root does not have the exact synthetic-test marker")
            }
            let runtime = root.appendingPathComponent("runtime", isDirectory: true)
            let prefix = root.appendingPathComponent("prefix", isDirectory: true)
            let support = root.appendingPathComponent("production-support", isDirectory: true)
            for directory in [runtime, prefix, support] {
                guard directory.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(root.path + "/") else {
                    throw Failure.invalid("runtime, prefix or support escaped the owned root")
                }
                if FileManager.default.fileExists(atPath: directory.path) {
                    let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    guard values.isDirectory == true, values.isSymbolicLink != true else {
                        throw Failure.invalid("owned directories must not be symlinks")
                    }
                }
            }
            guard FileManager.default.fileExists(atPath: runtime.appendingPathComponent("bin/wine").path),
                  FileManager.default.fileExists(atPath: prefix.appendingPathComponent("drive_c/windows/system32").path) else {
                throw Failure.invalid("prepare the private clone and prefix with test_backends.py first")
            }
            let output: Output
            if arguments[0] == "recover" {
                try GraphicsRuntimeDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)
                output = Output(action: "recover", backend: nil, componentID: nil, componentDirectory: nil,
                                stagedFileCount: nil, vendorExtensionsReady: nil, environment: [:])
            } else {
                guard arguments.count >= 3, let backend = GraphicsBackend(rawValue: arguments[2]) else {
                    throw Failure.invalid("stage requires dxmt or gptk")
                }
                let store = GraphicsComponentStore(supportDirectory: support)
                let component: GraphicsComponentStore.Component
                if arguments.count >= 4 {
                    let source = URL(fileURLWithPath: arguments[3], isDirectory: true)
                    if backend == .dxmt { component = try await store.prepareDXMT(bundledDirectory: source) }
                    else { component = try await store.importComponent(from: source, backend: backend) }
                } else if let selected = try await store.selected(backend: backend) {
                    component = selected
                } else { throw Failure.invalid("first import needs a source component directory") }
                let vendorExtensions = arguments.contains("--vendor-extensions")
                let deployed = try GraphicsRuntimeDeployment.stage(component: component, runtimeRootURL: runtime,
                                                                   prefixURL: prefix, enableVendorExtensions: vendorExtensions)
                let environment = GraphicsLaunchEnvironment.applying(component: component, vendorExtensions: vendorExtensions,
                    to: ["WINEDLLOVERRIDES": "winemenubuilder.exe=d"])
                output = Output(action: "stage", backend: backend.rawValue, componentID: component.id,
                    componentDirectory: component.directoryURL.path, stagedFileCount: deployed.stagedFileCount,
                    vendorExtensionsReady: deployed.vendorExtensionsReady, environment: environment)
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            print(String(decoding: try encoder.encode(output), as: UTF8.self))
        } catch {
            FileHandle.standardError.write(Data(("Backend fixture failed: \(error.localizedDescription)\n").utf8))
            exit(1)
        }
    }
}
