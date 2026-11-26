import Darwin
import Foundation

@_silgen_name("miplay_cdn_fetch")
nonisolated private func fetchFromCDN(
    _ url: UnsafePointer<CChar>, _ host: UnsafePointer<CChar>, _ address: UnsafePointer<CChar>,
    _ range: UnsafePointer<CChar>?, _ ifRange: UnsafePointer<CChar>?, _ limit: Int, _ timeout: Int32,
    _ context: UnsafeMutableRawPointer,
    _ cancelled: @convention(c) (UnsafeMutableRawPointer) -> Int32,
    _ headers: @convention(c) (UnsafeMutableRawPointer, Int, UnsafePointer<CChar>, UnsafePointer<CChar>,
                               UnsafePointer<CChar>, Int64, UnsafeMutablePointer<Int>) -> Int32,
    _ body: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>, _ length: UnsafeMutablePointer<Int>
) -> Int32

/// Headers and body are delivered synchronously on one worker. Cancellation can
/// arrive from a Swift task on another thread while libcurl is receiving data.
nonisolated private final class CDNRequestContext: @unchecked Sendable {
    let url: URL
    let validate: SophonBoundedTransport.ResponseLimit?
    var response: HTTPURLResponse?
    var headerError: Error?
    private let lock = NSLock()
    private var cancelled = false

    init(url: URL, validate: SophonBoundedTransport.ResponseLimit?) {
        self.url = url
        self.validate = validate
    }

    func cancel() { lock.withLock { cancelled = true } }
    var isCancelled: Bool { lock.withLock { cancelled } }

    func receive(status: Int, range: String, encoding: String, etag: String, length: Int64, limit: inout Int) -> Int32 {
        var fields: [String: String] = [:]
        if !range.isEmpty { fields["Content-Range"] = range }
        if !encoding.isEmpty { fields["Content-Encoding"] = encoding }
        if !etag.isEmpty { fields["ETag"] = etag }
        if length >= 0 { fields["Content-Length"] = String(length) }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: fields) else { return 0 }
        do {
            if let validate { limit = min(limit, try validate(response)) }
            guard limit >= 0 else { return 0 }
            self.response = response
            return 1
        } catch {
            headerError = error
            return 0
        }
    }
}

extension SophonCDNRouter {
    nonisolated static func fetch(_ request: URLRequest, address: String, limit: Int, timeout: Int = 30,
                                 responseLimit: SophonBoundedTransport.ResponseLimit? = nil) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, let host = url.host, limit >= 0, let seconds = Int32(exactly: timeout) else {
            throw URLError(.badURL)
        }
        let rangeHeader = request.value(forHTTPHeaderField: "Range")
        if let rangeHeader, !rangeHeader.hasPrefix("bytes=") { throw URLError(.badURL) }
        let range = rangeHeader.map { String($0.dropFirst("bytes=".count)) }
        let ifRange = request.value(forHTTPHeaderField: "If-Range")
        let context = CDNRequestContext(url: url, validate: responseLimit)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    var bytes: UnsafeMutablePointer<UInt8>?
                    var count = 0
                    let code = fetchFromCDN(url.absoluteString, host, address, range, ifRange, limit, seconds,
                                            Unmanaged.passUnretained(context).toOpaque(), { opaque in
                        Unmanaged<CDNRequestContext>.fromOpaque(opaque).takeUnretainedValue().isCancelled ? 1 : 0
                    }, { opaque, status, range, encoding, tag, length, limit in
                        Unmanaged<CDNRequestContext>.fromOpaque(opaque).takeUnretainedValue()
                            .receive(status: status, range: String(cString: range), encoding: String(cString: encoding),
                                     etag: String(cString: tag), length: length, limit: &limit.pointee)
                    }, &bytes, &count)
                    let data = bytes.map { Data(bytesNoCopy: $0, count: count, deallocator: .free) } ?? Data()
                    if context.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else if let error = context.headerError {
                        continuation.resume(throwing: error)
                    } else if code == 0, let response = context.response {
                        continuation.resume(returning: (data, response))
                    } else {
                        continuation.resume(throwing: NSError(domain: "MiPlay.SophonCDN", code: Int(code)))
                    }
                }
            }
        } onCancel: { context.cancel() }
    }
}
