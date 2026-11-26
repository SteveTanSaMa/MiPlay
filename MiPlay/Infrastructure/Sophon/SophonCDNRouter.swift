import CFNetwork
import Darwin
import Foundation
import Network

/// Ranks the addresses for the resource hostname supplied by the official manifest.
/// The canonical URL (including signed query items) remains the download identity.
actor SophonCDNRouter {
    typealias Probe = @Sendable (String, Range<Int>) async throws -> Duration
    typealias Resolve = @Sendable (String) async -> [String]
    private struct Ranking {
        var addresses: [String]
        let until: ContinuousClock.Instant
    }

    private let resolve: Resolve
    private let permitsDirect: @Sendable (URL) -> Bool
    private var rankings: [String: Ranking] = [:]
    private var probing = Set<String>()

    init?(configuration: URLSessionConfiguration) {
        let systemProtocols = Set((URLSessionConfiguration.default.protocolClasses ?? []).map(ObjectIdentifier.init))
        guard (configuration.protocolClasses ?? []).allSatisfy({ systemProtocols.contains(ObjectIdentifier($0)) }),
              configuration.proxyConfigurations.isEmpty, configuration.connectionProxyDictionary == nil,
              configuration.httpAdditionalHeaders?.isEmpty != false else { return nil }
        permitsDirect = { Self.systemPermitsDirect($0) }
        resolve = { await Self.resolveHost($0) }
    }

    init(resolve: @escaping Resolve, permitsDirect: @escaping @Sendable (URL) -> Bool) {
        self.resolve = resolve
        self.permitsDirect = permitsDirect
    }

    func preferredAddress(for url: URL, size: Int, probe: @escaping Probe) async throws -> String? {
        try Task.checkCancellation()
        guard url.scheme == "https", url.port == nil || url.port == 443, url.user == nil, url.password == nil,
              let host = url.host?.lowercased() else { return nil }
        guard permitsDirect(url) else {
            rankings.removeValue(forKey: host)
            return nil
        }
        if let ranking = rankings[host], ranking.until > .now { return ranking.addresses.first }

        // Let other chunks start on the normal system route while the first
        // sufficiently large object supplies an identical sample on each node.
        let sampleSize = 128 * 1024
        guard size >= sampleSize, probing.insert(host).inserted else { return nil }
        defer { probing.remove(host) }
        let candidates = await resolve(host)
        try Task.checkCancellation()
        var results: [(String, Duration)] = []
        if candidates.count > 1 {
            results = await withTaskGroup(of: (String, Duration)?.self) { group in
                for address in candidates.prefix(8) {
                    group.addTask {
                        guard let elapsed = try? await probe(address, 0..<sampleSize) else { return nil }
                        return (address, elapsed)
                    }
                }
                var successful: [(String, Duration)] = []
                for await sample in group {
                    if let sample { successful.append(sample) }
                }
                return successful
            }
        }
        try Task.checkCancellation()
        guard permitsDirect(url) else { return nil }
        let ranked = results.sorted { $0.1 < $1.1 }.map(\.0)
        rankings[host] = Ranking(addresses: ranked, until: .now.advanced(by: ranked.isEmpty ? .seconds(60) : .seconds(600)))
        return ranked.first
    }

    func reject(address: String, for url: URL) {
        guard let host = url.host?.lowercased(), var ranking = rankings[host] else { return }
        ranking.addresses.removeAll { $0 == address }
        rankings[host] = ranking.addresses.isEmpty ? Ranking(addresses: [], until: .now.advanced(by: .seconds(60))) : ranking
    }

    private nonisolated static func systemPermitsDirect(_ url: URL) -> Bool {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue(),
              let routes = CFNetworkCopyProxiesForURL(url as CFURL, settings).takeRetainedValue() as? [[String: Any]],
              !routes.isEmpty else { return false }
        return routes.allSatisfy { $0[kCFProxyTypeKey as String] as? String == kCFProxyTypeNone as String }
    }

    private nonisolated static func resolveHost(_ host: String) async -> [String] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                var hints = addrinfo()
                hints.ai_family = AF_UNSPEC
                hints.ai_socktype = SOCK_STREAM
                hints.ai_flags = AI_ADDRCONFIG
                var head: UnsafeMutablePointer<addrinfo>?
                guard getaddrinfo(host, "443", &hints, &head) == 0, let head else {
                    continuation.resume(returning: [])
                    return
                }
                defer { freeaddrinfo(head) }
                var addresses: [String] = []
                var next: UnsafeMutablePointer<addrinfo>? = head
                while let item = next {
                    next = item.pointee.ai_next
                    var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    guard getnameinfo(item.pointee.ai_addr, item.pointee.ai_addrlen, &name,
                                      socklen_t(name.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
                    let address = String(cString: name)
                    if isPublicAddress(address), !addresses.contains(address) { addresses.append(address) }
                }
                continuation.resume(returning: addresses)
            }
        }
    }

    /// A proxy can return a synthetic DNS address (e.g. 198.18.0.0/15).
    /// Leave routing those addresses to the system session.
    nonisolated static func isPublicAddress(_ address: String) -> Bool {
        if let ip = IPv4Address(address) {
            let b = Array(ip.rawValue)
            switch (b[0], b[1]) {
            case (0, _), (10, _), (100, 64...127), (127, _), (169, 254), (172, 16...31),
                 (192, 168), (198, 18...19), (224...255, _): return false
            default: return true
            }
        }
        guard let ip = IPv6Address(address) else { return false }
        return ip.rawValue.first.map { $0 & 0xe0 == 0x20 } ?? false
    }
}
