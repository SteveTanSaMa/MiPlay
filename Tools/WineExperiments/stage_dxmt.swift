import Foundation

// This fixture links the production store. Only local archive and signature
// utilities are needed, with no launcher or game code linked.
final class ProcessManager: @unchecked Sendable {
    func launchAndWait(executablePath: String, arguments: [String], timeout: TimeInterval) async throws -> String {
        precondition(["/usr/bin/tar", "/usr/bin/unzip", "/usr/bin/codesign"].contains(executablePath))
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw FixtureFailure.invalid(output) }
        return output
    }
}

nonisolated enum L10n {
    static func text(_ value: String, _ arguments: CVarArg...) -> String {
        arguments.isEmpty ? value : String(format: value, arguments: arguments)
    }
}
nonisolated enum DXMTReleaseFailure: Error { case invalid(String) }
nonisolated enum FixtureFailure: Error { case invalid(String) }

@main struct Fixture {
    static func main() async throws {
        let args = CommandLine.arguments
        guard args.count == 4, ["stage", "recover"].contains(args[1]) else {
            throw FixtureFailure.invalid("usage: stage-dxmt stage|recover SMOKE_ROOT PINNED_DXMT_ZIP")
        }
        let root = URL(fileURLWithPath: args[2]).resolvingSymlinksInPath()
        let marker = root.appendingPathComponent(".miplay-graphics-synthetic-root")
        let temp = URL(fileURLWithPath: "/private/tmp").resolvingSymlinksInPath().path
        guard root.deletingLastPathComponent().path == temp,
              root.lastPathComponent.hasPrefix("miplay-arm64-smoke-"),
              try String(contentsOf: marker, encoding: .utf8) == "Owned synthetic graphics test only.\n" else {
            throw FixtureFailure.invalid("expected a private synthetic smoke root")
        }
        let generationPath = try String(contentsOf: root.appendingPathComponent("generation-path"), encoding: .utf8)
        let generation = URL(fileURLWithPath: generationPath).resolvingSymlinksInPath()
        guard generation.path.hasPrefix(root.path + "/") else { throw FixtureFailure.invalid("generation escaped the smoke root") }
        let runtime = generation.appendingPathComponent("runtime")
        let prefix = generation.appendingPathComponent("prefix")
        if args[1] == "recover" {
            try ExperimentalDXMTDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)
        } else {
            let component = try await ExperimentalDXMTComponentStore(supportDirectory: root.appendingPathComponent("support"))
                .prepareDXMT(archiveURL: URL(fileURLWithPath: args[3]))
            let result = try ExperimentalDXMTDeployment.stage(component: component, runtimeRootURL: runtime, prefixURL: prefix)
            print("\(component.displayName) staged \(result.stagedFileCount) files")
        }
    }
}
