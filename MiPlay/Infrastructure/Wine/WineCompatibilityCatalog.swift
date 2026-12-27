import Foundation

/// The bundled catalog also supplies the stock pins for the build tools.
nonisolated enum WineCompatibilityCatalog {
    enum Role: String, CaseIterable, Hashable, Sendable {
        case windowDriver, windowLoader, audio
        case hapticsUnixBus, hapticsAudio, hapticsWindowsBus, hapticsMMDevice, input
        case exit, passwordFallback
        case crypt32, wintrust

        var target: (unix: Bool, name: String) {
            switch self {
            case .windowDriver: (true, "winemac.so")
            case .windowLoader: (true, "wine")
            case .audio, .hapticsAudio: (true, "winecoreaudio.so")
            case .hapticsUnixBus: (true, "winebus.so")
            case .hapticsWindowsBus: (false, "winebus.sys")
            case .hapticsMMDevice: (false, "mmdevapi.dll")
            case .input: (false, "dinput8.dll")
            case .exit: (false, "ntdll.dll")
            case .passwordFallback: (false, "dwrite.dll")
            case .crypt32: (false, "crypt32.dll")
            case .wintrust: (false, "wintrust.dll")
            }
        }

        var stockPath: String {
            let (unix, name) = target
            return "lib/wine/\(unix ? "x86_64-unix" : "x86_64-windows")/\(name)"
        }

        static let haptics: [Self] = [.hapticsUnixBus, .hapticsAudio, .hapticsWindowsBus, .hapticsMMDevice]
    }

    enum GraphicsEnvironment: String, Decodable, Sendable {
        case crossOver, componentDirectories
    }

    struct WindowRegistration: Decodable, Sendable {
        enum EntryPoint: String, Decodable, Sendable {
            case driver, loader

            var artifact: Role { self == .driver ? .windowDriver : .windowLoader }
        }

        let entryPoint: EntryPoint
        let usesCrossOverLoaderPaths: Bool
        /// Whether the patched window driver consumes `MIPLAY_GUI_GAME_NAME`
        /// and `MIPLAY_GUI_GAME_ICON`. Loader-only drivers take the name and
        /// icon from the signed `GameWindow.app` bundle instead. Absent in
        /// older catalogs means the branded driver behavior.
        let providesGameIdentity: Bool?

        var usesGameIdentityEnvironment: Bool { providesGameIdentity ?? true }
    }

    struct PrefixBootstrap: Decodable, Sendable {
        static let standard = Self(suppressOptionalInstallers: false, timeoutSeconds: 60)

        let suppressOptionalInstallers: Bool
        let timeoutSeconds: UInt16

        var dllOverrides: String {
            suppressOptionalInstallers ? "winemenubuilder.exe=d;mscoree,mshtml=d" : "winemenubuilder.exe=d"
        }
    }

    struct Profile: Decodable, Sendable {
        let stock: [String: String]
        let artifacts: [String: String]
        let requirements: [String: [String]]
        let windowRegistration: WindowRegistration?
        let graphicsEnvironment: GraphicsEnvironment
        let lsfgBackends: [GraphicsBackend]
        let prefixBootstrap: PrefixBootstrap
        let providesMemoryDiagnostics: Bool
        let exitCleanupBuiltIn: Bool

        func artifact(_ role: Role, in assets: URL) -> URL? {
            artifacts[role.rawValue].map { assets.appendingPathComponent($0) }
        }

        func bundledArtifacts(in assets: URL?) -> [Role: URL] {
            guard let assets else { return [:] }
            return Role.allCases.reduce(into: [:]) { urls, role in
                urls[role] = artifact(role, in: assets)
            }
        }

        func requiredStock(for role: Role) -> [String] {
            [role.stockPath] + (requirements[role.rawValue] ?? [])
        }

        fileprivate var isValid: Bool {
            let roles = Set(Role.allCases.map(\.rawValue))
            guard !(exitCleanupBuiltIn && artifacts[Role.exit.rawValue] != nil),
                  prefixBootstrap.timeoutSeconds > 0,
                  artifacts.keys.allSatisfy(roles.contains),
                  requirements.keys.allSatisfy(roles.contains),
                  artifacts.values.allSatisfy(WineCompatibilityCatalog.isRelativePath),
                  stock.allSatisfy({ WineCompatibilityCatalog.isRelativePath($0.key)
                      && WineCompatibilityCatalog.isSHA256($0.value) }) else { return false }
            if let windowRegistration, artifacts[windowRegistration.entryPoint.artifact.rawValue] == nil {
                return false
            }
            return Role.allCases.allSatisfy { role in
                let hasDependencies = requirements[role.rawValue] != nil
                let isUsed = artifacts[role.rawValue] != nil || (role == .exit && exitCleanupBuiltIn) || hasDependencies
                return !isUsed || requiredStock(for: role).allSatisfy { stock[$0] != nil }
            }
        }
    }

    private struct Manifest: Decodable {
        let schemaVersion: Int
        let profiles: [String: Profile]
    }

    private static let profiles: [String: Profile] = {
        guard let assets = LaunchCompatibilityEnvironment.bundledAssetRootURL(),
              let data = try? Data(contentsOf: assets.appendingPathComponent("wine-compatibility.json")) else { return [:] }
        return decode(data)
    }()

    static func profile(for runtimeTag: String) -> Profile? { profiles[runtimeTag] }

    static func supportsLSFG(runtimeTag: String, backend: GraphicsBackend) -> Bool {
        profiles[runtimeTag]?.lsfgBackends.contains(backend) == true
    }

    static func decode(_ data: Data) -> [String: Profile] {
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              manifest.schemaVersion == 1 else { return [:] }
        return manifest.profiles.filter { $0.value.isValid }
    }

    private static func isRelativePath(_ path: String) -> Bool {
        !path.isEmpty && !path.contains("\\") && !path.contains("\0")
            && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".."
        }
    }

    private static func isSHA256(_ digest: String) -> Bool {
        digest.utf8.count == 64 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
