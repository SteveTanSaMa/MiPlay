import Foundation
import XCTest
@testable import MiPlay

final class SophonCDNRouterTests: XCTestCase {
    private let url = URL(string: "https://cdn.example.com/chunk?token=fixture")!

    func testRanksTheSameRangeUsesCacheAndFallsBackAfterFailures() async throws {
        let router = SophonCDNRouter(resolve: { _ in ["a", "b", "c"] }, permitsDirect: { _ in true })
        let best = try await router.preferredAddress(for: url, size: 2_000_000) { address, range in
            XCTAssertEqual(range, 0..<(128 * 1024))
            switch address {
            case "a": return .milliseconds(80)
            case "b": throw URLError(.cannotConnectToHost)
            default: return .milliseconds(30)
            }
        }
        XCTAssertEqual(best, "c")
        let cachedOnly: SophonCDNRouter.Probe = { _, _ in XCTFail("Rankings should be reused across chunks"); return .zero }
        let cached = try await router.preferredAddress(for: url, size: 20, probe: cachedOnly)
        XCTAssertEqual(cached, "c")
        await router.reject(address: "c", for: url)
        let next = try await router.preferredAddress(for: url, size: 20, probe: cachedOnly)
        XCTAssertEqual(next, "a")
        await router.reject(address: "a", for: url)
        let fallback = try await router.preferredAddress(for: url, size: 200_000, probe: cachedOnly)
        XCTAssertNil(fallback)
    }

    func testSingleAddressAndProxiedRequestsUseSystemSession() async throws {
        for direct in [false, true] {
            let router = SophonCDNRouter(resolve: { _ in
                XCTAssertTrue(direct, "A proxied request must not perform a direct DNS lookup")
                return ["one"]
            }, permitsDirect: { _ in direct })
            let address = try await router.preferredAddress(for: url, size: 2_000_000) { _, _ in
                XCTFail("No competing direct nodes to measure")
                return .zero
            }
            XCTAssertNil(address)
        }
        let explicit = URLSessionConfiguration.ephemeral
        explicit.connectionProxyDictionary = ["HTTPSEnable": 1]
        XCTAssertNil(SophonCDNRouter(configuration: explicit))
        for ip in ["127.0.0.1", "198.18.1.3", "192.168.1.4", "::1", "fd00::1"] {
            XCTAssertFalse(SophonCDNRouter.isPublicAddress(ip), ip)
        }
    }
}
