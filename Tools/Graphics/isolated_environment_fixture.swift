import Darwin
import Foundation

@_silgen_name("flock")
private func fixtureFlock(_ descriptor: Int32, _ operation: Int32) -> Int32

/// Compiled with production storage, runtime models and graphics deployment.
/// The accompanying Python runner owns every Wine process; this helper holds
/// per-environment filesystem locks until the runner has drained both servers.
@main
struct IsolatedEnvironmentFixture {
    enum Failure: Error, LocalizedError {
        case invalid(String)
        var errorDescription: String? {
            switch self { case .invalid(let reason): return reason }
        }
    }

    static func emit(_ value: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        FileHandle.standardOutput.write(data + Data([10]))
    }

    static func main() async {
        var locks: [Int32] = []
        defer { for descriptor in locks { close(descriptor) } }
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            guard args.count == 4 else {
                throw Failure.invalid("usage: isolated_environment_fixture OWNED_ROOT EVIDENCE_NAME DXMT_SOURCE GPTK_SOURCE")
            }
            let root = URL(fileURLWithPath: args[0], isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
            let temporary = URL(fileURLWithPath: "/tmp", isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
            guard root.path.hasPrefix(temporary.path + "/"), args[1].hasPrefix("isolated-environments"),
                  args[1].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else {
                throw Failure.invalid("root or evidence name is not owned by this synthetic test")
            }
            let marker = root.appendingPathComponent(".miplay-graphics-synthetic-root")
            let values = try marker.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  try String(contentsOf: marker, encoding: .utf8) == "Owned synthetic graphics test only.\n" else {
                throw Failure.invalid("missing exact synthetic-test ownership marker")
            }
            let seedRuntime = root.appendingPathComponent("runtime", isDirectory: true)
            let seedPrefix = root.appendingPathComponent("prefix", isDirectory: true)
            for directory in [seedRuntime, seedPrefix] {
                try WineGameEnvironmentStorage.requireUnaliased(directory, beneath: root)
            }
            guard !WineGameEnvironmentStorage.exists(seedPrefix.appendingPathComponent(".miplay-graphics-deployment")) else {
                throw Failure.invalid("recover the private seed's pending graphics transaction first")
            }
            let source = ManagedWineRuntime(tagName: WineVersionManager.fixedRuntimeTag, rootURL: seedRuntime)
            let sourceStamp = try WineGameEnvironmentStorage.stamp(runtime: seedRuntime)
            let fingerprint = try WineGameEnvironmentStorage.fingerprint(runtime: seedRuntime)
            let support = root.appendingPathComponent(args[1]).appendingPathComponent("component-store")
            let store = GraphicsComponentStore(supportDirectory: support)
            var environments: [String: WineGameEnvironmentStorage.Stored] = [:]
            var components: [String: GraphicsComponentStore.Component] = [:]
            var descriptions: [String: [String: String]] = [:]
            for (backend, input) in [(GraphicsBackend.dxmt, args[2]), (.gptk, args[3])] {
                let gameID = "synthetic-\(args[1])-\(backend.rawValue)"
                let roots = try WineGameEnvironmentStorage.roots(support: root, gameID: gameID)
                try FileManager.default.createDirectory(at: roots.game, withIntermediateDirectories: true)
                let descriptor = open(roots.lock.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
                guard descriptor >= 0 else { throw Failure.invalid("cannot create private environment lock") }
                guard fixtureFlock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                    close(descriptor)
                    throw Failure.invalid("private environment is already in use")
                }
                locks.append(descriptor)
                guard try WineGameEnvironmentStorage.snapshot(support: root, gameID: gameID) == nil else {
                    throw Failure.invalid("use a new evidence name; prior environments are retained")
                }
                let stored = try WineGameEnvironmentStorage.publish(support: root, gameID: gameID,
                    sourceRuntime: source, fingerprint: fingerprint, sourceStamp: sourceStamp,
                    previous: nil, sharedPrefix: seedPrefix)
                let component = try await store.importComponent(from: URL(fileURLWithPath: input), backend: backend)
                environments[backend.rawValue] = stored
                components[backend.rawValue] = component
                descriptions[backend.rawValue] = ["gameID": gameID, "runtime": stored.snapshot.runtime.rootURL.path,
                    "prefix": stored.snapshot.prefix.path, "componentDirectory": component.directoryURL.path,
                    "componentID": component.id]
            }
            guard try WineGameEnvironmentStorage.fingerprint(runtime: seedRuntime) == fingerprint else {
                throw Failure.invalid("seed runtime changed while creating environments")
            }
            try emit(["event": "ready", "environments": descriptions,
                      "scope": "production filesystem publication and graphics deployment; provider/orchestrator lifecycle is tested separately"])
            while let line = readLine() {
                let fields = line.split(separator: " ").map(String.init)
                if fields == ["quit"] {
                    guard environments.values.allSatisfy({ !WineGameEnvironmentStorage.exists(
                        $0.snapshot.prefix.url.appendingPathComponent(".miplay-graphics-deployment")) }) else {
                        throw Failure.invalid("drain and recover both private environments before quitting")
                    }
                    try emit(["event": "finished"])
                    return
                }
                guard fields.count == 2, let stored = environments[fields[1]], let component = components[fields[1]] else {
                    throw Failure.invalid("expected stage|recover dxmt|gptk, or quit")
                }
                switch fields[0] {
                case "stage":
                    let deployed = try GraphicsRuntimeDeployment.stage(component: component,
                        runtimeRootURL: stored.snapshot.runtime.rootURL, prefixURL: stored.snapshot.prefix.url,
                        enableVendorExtensions: false)
                    let environment = GraphicsLaunchEnvironment.applying(component: component, vendorExtensions: false,
                        to: ["WINEDLLOVERRIDES": "winemenubuilder.exe=d"])
                    try emit(["event": "staged", "backend": fields[1], "stagedFileCount": deployed.stagedFileCount,
                              "environment": environment])
                case "recover":
                    try GraphicsRuntimeDeployment.recover(runtimeRootURL: stored.snapshot.runtime.rootURL,
                                                          prefixURL: stored.snapshot.prefix.url)
                    try emit(["event": "recovered", "backend": fields[1]])
                default: throw Failure.invalid("unknown command")
                }
            }
            // Never restore deployed files here: Wine may still be using them.
            throw Failure.invalid("controller ended without confirming private server cleanup")
        } catch {
            FileHandle.standardError.write(Data(("Isolation fixture failed: \(error.localizedDescription)\n").utf8))
            exit(1)
        }
    }
}
