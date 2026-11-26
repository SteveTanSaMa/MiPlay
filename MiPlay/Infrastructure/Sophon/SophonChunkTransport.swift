import Foundation

/// Shares one pool between ordinary chunk GETs, parallel byte ranges and CDN probes.
actor SophonChunkTransport {
    nonisolated static let maximumConcurrentRequests = 16
    private static let rangeSize = 512 * 1024
    private static let minimumRangedSize = 3 * rangeSize
    private let transport: SophonBoundedTransport
    private let router: SophonCDNRouter?
    private var ignoresRange = Set<String>()
    private var activeRequests = 0
    private var waiting: [(UUID, CheckedContinuation<Void, Error>)] = []

    private enum RangeError: Error { case ignored }
    private struct Transfer {
        let data: Data
        let response: HTTPURLResponse
        let elapsed: Duration
    }

    init(configuration: URLSessionConfiguration) {
        self.router = SophonCDNRouter(configuration: configuration)
        let config = configuration.copy() as! URLSessionConfiguration
        config.httpMaximumConnectionsPerHost = Self.maximumConcurrentRequests
        config.urlCache = nil
        self.transport = SophonBoundedTransport(configuration: config)
    }

    deinit { transport.invalidate() }

    /// Decompression and the official hash are checked on the caller's task so
    /// independent chunks can be decoded in parallel. A corrupt replica loses
    /// its ranking just as a node returning an invalid range would.
    @concurrent nonisolated func download(_ url: URL, compressedSize size: Int, useSystemRoute: Bool = false,
                              validating: @Sendable (Data) throws -> Data = { $0 }) async throws -> Data {
        guard url.scheme == "https", let host = url.host, (0...512 * 1024 * 1024).contains(size) else {
            throw SophonProtocolError.invalidResponse("受限下载地址无效")
        }
        try Task.checkCancellation()
        let address: String?
        if useSystemRoute { address = nil }
        else {
            address = try await router?.preferredAddress(for: url, size: size) { address, range in
                try await self.read(url, size: size, range: range, address: address, probe: true).elapsed
            }
        }
        let origin = "\(host.lowercased()):\(url.port ?? 443)/\(address ?? "")"
        do {
            let bytes = try await receiveObject(url, size: size, address: address, origin: origin)
            try Task.checkCancellation()
            return try validating(bytes)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            if let address { await router?.reject(address: address, for: url) }
            throw error
        }
    }

    private func receiveObject(_ url: URL, size: Int, address: String?, origin: String) async throws -> Data {
        // An independent compressed chunk already fills one connection. When
        // the pool is nearly full, splitting it adds an extra HTTP round trip.
        let busy = activeRequests >= Self.maximumConcurrentRequests * 3 / 4
        if busy || size < Self.minimumRangedSize || ignoresRange.contains(origin) {
            return try await read(url, size: size, address: address).data
        }
        // The first request accepts a whole 200 response when the server ignores
        // Range. This avoids downloading the entire object on every connection.
        let firstRange = 0..<Self.rangeSize
        let first = try await read(url, size: size, range: firstRange, address: address, acceptsWhole: true)
        if first.response.statusCode == 200 {
            ignoresRange.insert(origin)
            return first.data
        }
        let ifRange = Self.strongValidator(first.response.value(forHTTPHeaderField: "ETag"))
        do {
            return try await remainingRanges(of: url, size: size, first: first.data, address: address, ifRange: ifRange)
        } catch RangeError.ignored {
            // A server or intermediary can change its response mid-object.
            // Discard all partial ranges and fetch a single consistent copy.
            // If-Range also permits 200 after an ETag change.
            if ifRange == nil { ignoresRange.insert(origin) }
            return try await read(url, size: size, address: address).data
        }
    }

    private nonisolated static func strongValidator(_ value: String?) -> String? {
        guard let value, (2..<512).contains(value.utf8.count),
              value.utf8.first == 34, value.utf8.last == 34,
              value.utf8.dropFirst().dropLast().allSatisfy({ (33...126).contains($0) && $0 != 34 }) else {
            return nil
        }
        return value
    }

    private func remainingRanges(of url: URL, size: Int, first: Data, address: String?,
                                 ifRange: String?) async throws -> Data {
        try await withThrowingTaskGroup(of: (Range<Int>, Data).self) { group in
            var assembled = Data(count: size)
            assembled.replaceSubrange(0..<first.count, with: first)
            var next = first.count
            func enqueue() {
                let range = next..<min(size, next + Self.rangeSize)
                next = range.upperBound
                group.addTask {
                    let piece = try await self.read(url, size: size, range: range, address: address, ifRange: ifRange)
                    return (range, piece.data)
                }
            }
            // Limit this object's outstanding work as well, so a large chunk
            // doesn't queue a whole extra wave ahead of other files.
            let fanout = max(1, Self.maximumConcurrentRequests - activeRequests)
            for _ in 0..<fanout where next < size { enqueue() }
            while let (range, bytes) = try await group.next() {
                try Task.checkCancellation()
                assembled.replaceSubrange(range, with: bytes)
                if next < size { enqueue() }
            }
            return assembled
        }
    }

    private func read(_ url: URL, size: Int, range: Range<Int>? = nil,
                      address: String?, acceptsWhole: Bool = false,
                      ifRange: String? = nil, probe: Bool = false) async throws -> Transfer {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let range {
            guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= size else {
                throw SophonProtocolError.invalidResponse("下载分块长度不符")
            }
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
            if let ifRange { request.setValue(ifRange, forHTTPHeaderField: "If-Range") }
        }
        let limit = acceptsWhole ? size : (range?.count ?? size)
        let validate: SophonBoundedTransport.ResponseLimit = { response in
            guard response.url?.scheme == "https", response.url?.host == url.host, response.url?.port == url.port,
                  (response.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity" else {
                throw SophonProtocolError.invalidResponse("下载响应头无效或内容过大")
            }
            let contentRange = response.value(forHTTPHeaderField: "Content-Range")
            let expected: Int
            if let range, response.statusCode == 206 {
                guard contentRange?.lowercased() == "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(size)" else {
                    throw SophonProtocolError.invalidResponse("下载分块长度不符")
                }
                if let ifRange, let etag = response.value(forHTTPHeaderField: "ETag"), etag != ifRange {
                    throw SophonProtocolError.invalidResponse("下载响应头无效或内容过大")
                }
                expected = range.count
            } else if response.statusCode == 200 && contentRange == nil {
                guard range == nil || acceptsWhole else { throw RangeError.ignored }
                expected = size
            } else {
                throw SophonProtocolError.invalidResponse("下载响应头无效或内容过大")
            }
            if let length = response.value(forHTTPHeaderField: "Content-Length") {
                guard length.utf8.allSatisfy({ (48...57).contains($0) }), Int(length) == expected else {
                    throw SophonProtocolError.invalidResponse("下载分块长度不符")
                }
            }
            return expected
        }

        try await acquire()
        defer { release() }
        try Task.checkCancellation()
        let start = ContinuousClock.now
        let result: (Data, HTTPURLResponse)
        if let address {
            result = try await SophonCDNRouter.fetch(request, address: address, limit: limit,
                                                     timeout: probe ? 4 : 30, responseLimit: validate)
        } else {
            result = try await transport.fetch(request, limit: limit, responseLimit: validate)
        }
        guard result.0.count == (try validate(result.1)) else {
            throw SophonProtocolError.corrupt("下载分块长度不符")
        }
        return Transfer(data: result.0, response: result.1, elapsed: start.duration(to: .now))
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        if activeRequests < Self.maximumConcurrentRequests {
            activeRequests += 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else { waiting.append((id, continuation)) }
            }
        } onCancel: {
            Task { await self.cancelWaiting(id) }
        }
    }

    private func cancelWaiting(_ id: UUID) {
        if let index = waiting.firstIndex(where: { $0.0 == id }) {
            waiting.remove(at: index).1.resume(throwing: CancellationError())
        }
    }

    private func release() {
        if waiting.isEmpty { activeRequests -= 1 }
        else { waiting.removeFirst().1.resume() }
    }
}
