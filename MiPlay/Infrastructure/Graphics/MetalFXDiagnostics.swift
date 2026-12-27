import Foundation
import Darwin

/// Correlate the game's PID with Metal layer statistics. A loaded PE is only
/// provenance evidence. Neither it nor a resolution ratio is a temporal frame.
nonisolated enum MetalFXDiagnostics {
    // metalperftrace can pretty-print one update over many physical lines.
    // Frame by JSON object, respecting strings and dropping oversized records.
    struct Objects {
        private var depth = 0
        private var quoted = false
        private var escaped = false
        private var overflow = false
        private var buffer = Data()

        mutating func consume(_ line: String) -> [Data] {
            var records = [Data]()
            for byte in line.utf8 {
                if depth == 0 && byte != 123 { continue }
                if quoted {
                    if escaped { escaped = false }
                    else if byte == 92 { escaped = true }
                    else if byte == 34 { quoted = false }
                } else if byte == 34 { quoted = true }
                else if byte == 123 { depth += 1 }
                else if byte == 125 { depth -= 1 }
                if buffer.count < 2 << 20 { buffer.append(byte) } else { overflow = true }
                if depth == 0 {
                    if !overflow { records.append(buffer) }
                    buffer = Data()
                    overflow = false
                }
            }
            return records
        }
    }

    static func samples(_ data: Data, pid: pid_t) -> [[String: Int]] {
        guard let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              record["PID"] as? Int == Int(pid),
              let layers = record["Layers"] as? [[String: Any]] else { return [] }
        return layers.enumerated().compactMap { index, layer in
            guard let window = (layer["Performance Stats"] ?? layer["Total Session Stats"]) as? [String: Any],
                  let presented = window["Presented Frame Stats"] as? [String: Any],
                  let frames = presented["Frame Count"] as? Int, (1...1_000_000).contains(frames) else { return nil }
            var row = ["layerIndex": index, "presented": frames]
            row["layerID"] = layer["Layer ID"] as? Int
            row["startMCT"] = window["Start Mach Continuous Time"] as? Int
            if let duration = window["Duration MCT Seconds"] as? Double, (0.001...120).contains(duration) {
                row["durationUs"] = Int((duration * 1_000_000).rounded())
                row["presentedMilliFPS"] = Int((Double(frames) * 1000 / duration).rounded())
            }
            func timing(_ container: [String: Any], _ key: String, _ field: String = "Average (ms)") -> Int? {
                guard let stats = container[key] as? [String: Any],
                      let value = stats[field] as? Double, (0...120000).contains(value) else { return nil }
                return Int((value * 1000).rounded())
            }
            let interval = "Frame-On-Glass Interval Stats"
            row["intervalUs"] = timing(window, interval)
            row["intervalStdDevUs"] = timing(window, interval, "StdDev (ms)")
            row["intervalMaxUs"] = timing(window, interval, "Max (ms)")
            row["drawableWaitUs"] = timing(presented, "Next Drawable Wait Walltime Stats")
            row["wallUs"] = timing(presented, "End-to-end Walltime Stats (Total)")
            if let gpu = timing(presented, "On-GPU Walltime Stats"), gpu > 0 { row["gpuUs"] = gpu }
            if let config = layer["Configuration"] as? [String: Any] {
                row["width"] = config["Width (pixels)"] as? Int
                row["height"] = config["Height (pixels)"] as? Int
            }
            if let stats = presented["Metal FX Scaling Ratio Stats"] as? [String: Any] {
                for key in ["Min", "Max", "Average"] {
                    if let ratio = stats[key] as? Double, (0...100).contains(ratio) {
                        row["ratioPPM" + key] = Int((ratio * 1_000_000).rounded())
                    }
                }
            }
            row["endMCT"] = window["End Mach Continuous Time"] as? Int
            // The system can omit counters. Keep missing values absent, never infer zero.
            func collect(_ dict: [String: Any], inFX: Bool) {
                for (key, value) in dict {
                    let k = key.lowercased().filter { $0.isLetter }
                    let fx = inFX || k.contains("metalfx")
                    if let child = value as? [String: Any] {
                        collect(child, inFX: fx)
                    } else if fx, let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                              let count = Int(n.stringValue), count >= 0 {
                        switch k.replacingOccurrences(of: "metalfx", with: "") {
                        case "temporalscalingframes", "temporalscalingcount", "temporalscaling", "temporalscalingframecount": row["temporal"] = count
                        case "spatialscalingframes", "spatialscalingcount", "spatialscaling", "spatialscalingframecount": row["spatial"] = count
                        case "frameinterpolatorenabledframes", "frameinterpolatorenabledcount", "frameinterpolationcount", "frameinterpolation": row["interpolation"] = count
                        case "enabledframes", "enabledcount", "scaledframes": row["scaled"] = count
                        case "denoisingscalingframes", "denoisingscalingcount": row["denoising"] = count
                        default: break
                        }
                    }
                }
            }
            collect(presented, inFX: false)
            return row
        }
    }

    /// Keep counters only on disk. Correlate adjacent proxy releases on the same thread.
    struct Streamline {
        var offset: UInt64 = 0
        var fragment = Data()
        var counts: [String: Int] = [:]

        private var lastRelease: (thread: String, proxy: UInt64)?

        private mutating func releaseProxy(_ line: String) {
            guard let tid = line.range(of: "[tid:"),
                  let end = line[tid.upperBound...].firstIndex(of: "]"),
                  let proxy = line.range(of: "Destroyed DXGISwapChain proxy 0x"),
                  let base = line.range(of: "native swap-chain 0x"),
                  let address = UInt64(line[proxy.upperBound...].prefix(while: { $0.isHexDigit }), radix: 16),
                  let target = UInt64(line[base.upperBound...].prefix(while: { $0.isHexDigit }), radix: 16),
                  address != 0, target != 0, address != target else {
                lastRelease = nil
                return
            }
            let thread = String(line[tid.upperBound..<end])
            counts["proxyReleases", default: 0] += 1
            if lastRelease?.thread == thread && lastRelease?.proxy == target {
                counts["nestedProxyReleases", default: 0] += 1
            }
            lastRelease = (thread, address)
        }

        mutating func consume(_ data: Data) {
            fragment.append(data)
            let parts = fragment.split(separator: 10, omittingEmptySubsequences: false)
            for line in parts.dropLast() {
                let text = String(decoding: line, as: UTF8.self)
                if text.contains("Destroyed DXGISwapChain proxy") {
                    releaseProxy(text)
                    continue
                }
                lastRelease = nil
                if let range = text.range(of: "eDLSSGStatusFail") {
                    let reason = text[range.lowerBound...].prefix(80).prefix { $0.isASCII && $0.isLetter }
                    if reason.count > 16, counts.count < 32 || counts[String(reason)] != nil {
                        counts[String(reason), default: 0] += 1
                    }
                } else if text.contains("DLSS-G is in invalid state") {
                    counts["invalidDLSSG", default: 0] += 1
                } else if text.contains("Skipping some Present() hooks") {
                    counts["presentHookWarnings", default: 0] += 1
                } else if text.contains("SetMaximumFrameLatency changed from") {
                    counts["latencyChanges", default: 0] += 1
                } else if text.contains("Failed to set flip config") {
                    counts["flipConfigFailures", default: 0] += 1
                } else if text.contains("SetMaximumFrameLatency(") && text.contains("failed") {
                    counts["latencyRejected", default: 0] += 1
                } else if text.contains("could not find exact constants for frame") {
                    counts["missingConstants", default: 0] += 1
                } else if text.contains("[streamline] error: Result::eErrorInvalidState") {
                    counts["invalidState", default: 0] += 1
                } else if text.contains("Recreating swapchain for Frame Generation change") {
                    counts["swapchainChanges", default: 0] += 1
                } else if text.contains("[streamline] DLSS-G resources freed") {
                    counts["fgReleased", default: 0] += 1
                } else if text.contains("[ffx] Upscaler Context VRAM") {
                    counts["ffxCreated", default: 0] += 1
                } else if text.contains("[streamline] error:") {
                    counts["otherErrors", default: 0] += 1
                }
            }
            fragment = Data((parts.last ?? Data()).suffix(512))
        }

        mutating func poll(_ log: URL, started: UInt64) -> [String: Int]? {
            let fd = open(log.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_mtimespec.tv_sec >= started, info.st_size >= offset else { return nil }
            do {
                guard info.st_size > offset else { return counts }
                try file.seek(toOffset: offset)
                if let data = try file.read(upToCount: 512 * 1024) {
                    consume(data)
                    offset += UInt64(data.count)
                }
                return counts
            } catch { return nil }
        }
    }

    @concurrent static func listen(_ identity: ARMRuntimeProbe.Process, layout: ARMRuntimeLayout,
                                   directory: URL, executable: String) async {
        let pid = identity.pid
        guard !Task.isCancelled, ARMRuntimeProbe.Process.read(pid) == identity else { return }
        let fd = open(directory.appendingPathComponent("metalfx.jsonl").path,
                      O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close() }
        let listener = Process()
        let pipe = Pipe()
        listener.executableURL = URL(fileURLWithPath: "/usr/bin/metalperftrace")
        listener.arguments = ["listen", "--json", "--interval", "1", "--pid", String(pid)]
        listener.qualityOfService = .utility
        listener.standardOutput = pipe
        listener.standardError = FileHandle.nullDevice
        listener.standardInput = FileHandle.nullDevice
        let prefix = layout.root.deletingLastPathComponent().appendingPathComponent("prefix")
        let game = URL(fileURLWithPath: executable).deletingLastPathComponent()
        var paths = ["slSR": game.appendingPathComponent("sl.dlss.dll"),
                     "slFG": game.appendingPathComponent("sl.dlss_g.dll")]
        for core in OptiScalerDeployment.cores {
            paths["wine-" + core] = layout.wine.appendingPathComponent("aarch64-windows/" + core)
            paths["system-" + core] = prefix.appendingPathComponent("drive_c/windows/system32/" + core)
            paths["local-" + core] = game.appendingPathComponent(core)
        }
        let modules = paths.compactMapValues { WineMappedFile($0.path) }
        func write(_ record: [String: Any]) throws {
            var data = try JSONSerialization.data(withJSONObject: record, options: .sortedKeys)
            data.append(10)
            try output.write(contentsOf: data)
        }
        do {
            try write(["pid": Int(pid), "source": "metalperftrace", "status": "starting"])
            try listener.run()
            defer { if listener.isRunning { listener.terminate() } }
            try await withTaskCancellationHandler {
                var count = 0
                var objects = Objects()
                var stream = Streamline()
                var plugin = Streamline()
                var mapped = Set<String>()
                let sl = directory.appendingPathComponent("streamline.log")
                let player = prefix.appendingPathComponent("drive_c/users/crossover/AppData/LocalLow/miHoYo/绝区零/Player.log")
                for try await line in pipe.fileHandleForReading.bytes.lines {
                    for data in objects.consume(line) {
                        guard !Task.isCancelled, ARMRuntimeProbe.Process.read(pid) == identity else { return }
                        let rows = samples(data, pid: pid)
                        guard !rows.isEmpty else { continue }
                        var record: [String: Any] = ["layers": rows, "received": Date().timeIntervalSince1970]
                        record["streamlineTotals"] = stream.poll(player, started: identity.seconds)
                        record["pluginTotals"] = plugin.poll(sl, started: identity.seconds)
                        // Missing or intentionally disabled DLLs must not cause a full
                        // process map walk every 15 seconds for the entire session.
                        if count <= 120 && count % 15 == 0 && (!mapped.isSuperset(of: ["slSR", "slFG"]) || !mapped.contains(where: { $0.contains("nvngx") })) {
                            var seen = Set<String>()
                            let complete = WineMappedFile.visitMappings(in: pid) { file in
                                for (name, module) in modules where module == file { seen.insert(name) }
                                return !Task.isCancelled
                            }
                            if complete, ARMRuntimeProbe.Process.read(pid) == identity {
                                mapped.formUnion(seen)
                                record["observedPE"] = seen.sorted()
                            }
                        }
                        try write(record)
                        count += 1
                        if count >= 21600 { return }
                    }
                }
            } onCancel: {
                if listener.isRunning { listener.terminate() }
            }
            try write(["status": "ended"])
        } catch {
            try? write(["status": "unavailable"])
        }
    }
}
