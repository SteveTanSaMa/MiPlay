import Darwin
import Foundation

/// Diagnostic only. A successful stage, a launch flag and a mapped framework
/// are three different things. Never combine evidence from sibling processes.
nonisolated struct ARMRuntimeProbe: Sendable {
    enum Translator: String, Sendable { case crossArch = "crossarch", fex }
    enum Image: Hashable, Sendable {
        case ntdll, crossBridge, crossArchitecture, fex, d3dMetal, d3dShared, wineMetal
    }
    struct Process: Equatable, Sendable {
        let pid: pid_t
        let seconds: UInt64
        let microseconds: UInt64

        static func read(_ pid: pid_t) -> Self? {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_uid == getuid(), info.pbi_status != UInt32(SZOMB) else { return nil }
            return Self(pid: pid, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
        }
    }

    struct Sample: Sendable {
        let process: Process
        let images: Set<Image>

        var translator: Translator? {
            // MetalSharp tries CrossArchitecture first. The framework can stay
            // mapped after initialization fails and the registry selects FEX.
            if images.contains(.fex) { return .fex }
            if images.isSuperset(of: [.crossBridge, .crossArchitecture]) { return .crossArch }
            return nil
        }

        var graphics: GraphicsBackend? {
            if images.contains(.wineMetal) {
                return images.isDisjoint(with: [.d3dMetal, .d3dShared]) ? .dxmt : nil
            }
            return images.isSuperset(of: [.d3dMetal, .d3dShared]) ? .gptk : nil
        }

        func confirmed(after previous: Self?) -> Evidence? {
            guard let previous, process == previous.process,
                  images.contains(.ntdll), previous.images.contains(.ntdll) else { return nil }
            return Evidence(process: process,
                            translator: translator == previous.translator ? translator : nil,
                            graphics: graphics == previous.graphics ? graphics : nil)
        }
    }

    struct Evidence: Sendable {
        let process: Process
        let translator: Translator?
        let graphics: GraphicsBackend?

        /// Keep a record of already emitted events across incomplete samples.
        /// Only a single pair of consecutive, complete samples can confirm
        /// both at once. Never use this history to finish the probe early.
        func recording(after previous: Self?) -> Self {
            guard let previous, previous.process == process else { return self }
            return Self(process: process, translator: translator ?? previous.translator,
                        graphics: graphics ?? previous.graphics)
        }
    }

    private let files: [WineMappedFile: Image]

    init(layout: ARMRuntimeLayout) {
        let paths: [(Image, URL)] = [
            (.ntdll, layout.wine.appendingPathComponent("aarch64-unix/ntdll.so")),
            (.crossArchitecture, layout.crossArchitecture), (.crossBridge, layout.crossBridge),
            (.fex, layout.fexBridge), (.d3dMetal, layout.d3dMetal),
            (.d3dShared, layout.d3dShared), (.wineMetal, layout.wineMetal)
        ]
        var files: [WineMappedFile: Image] = [:]
        for (image, url) in paths {
            if let file = WineMappedFile(url.path) { files[file] = image }
        }
        self.files = files
    }

    @concurrent func sample(executable: String, displayName: String? = nil) async -> Sample? {
        var match: Sample?
        guard files.values.contains(.ntdll) else { return nil }
        for pid in WineMappedFile.namedProcesses(executable, displayName: displayName) {
            guard !Task.isCancelled else { return nil }
            guard let process = Process.read(pid) else { continue }
            var images: Set<Image> = []
            let complete = WineMappedFile.visitMappings(in: pid) { file in
                if let image = files[file] { images.insert(image) }
                return !Task.isCancelled
            }
            // The Unix ntdll belongs to this game's private Wine generation.
            // Unlike the PE, it need not be mapped through a temporary section.
            guard complete, images.contains(.ntdll), Process.read(pid) == process else { continue }
            guard match == nil else { return nil }
            match = Sample(process: process, images: images)
        }
        return match
    }
}
