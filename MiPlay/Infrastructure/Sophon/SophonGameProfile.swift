import Foundation

/// Paths used to detect installed voice packages. Each supported game must
/// explicitly provide its own markers; a new game cannot inherit another
/// title's layout merely because it uses Sophon.
nonisolated enum SophonGameProfile {
    static func gameID(for game: GameType, region: GameClientRegion) throws -> String {
        guard let id = game.officialGameID(for: region) else {
            throw SophonProtocolError.unsupported("此游戏暂不支持该客户端的 Sophon 下载")
        }
        return id
    }

    static func executable(for game: GameType, region: GameClientRegion) -> String {
        game.executableName(for: region)
    }

    static func downloadEndpoint(_ method: String, region: GameClientRegion) -> URLComponents {
        let host = region == .global ? "sg-public-api.hoyoverse.com" : "api-takumi.mihoyo.com"
        var endpoint = URLComponents()
        endpoint.scheme = "https"
        endpoint.host = host
        endpoint.path = "/downloader/sophon_chunk/api/\(method)"
        return endpoint
    }

    static func audioResources(for game: GameType, region: GameClientRegion = .cn) -> [(String, String, String)] {
        switch game {
        case .genshinImpact:
            let data = region == .global ? "GenshinImpact_Data" : "YuanShen_Data"
            let voices = [("zh-cn", "Chinese"), ("en-us", "English(US)"), ("ja-jp", "Japanese"), ("ko-kr", "Korean")]
            return voices.map { language, name in
                (language, name, "\(data)/StreamingAssets/AudioAssets/\(name)")
            }
        case .honkaiStarRail:
            return [("zh-cn", "Chinese", "StarRail_Data/Persistent/Audio/AudioPackage/Windows/Chinese(PRC)"),
                    ("en-us", "English(US)", "StarRail_Data/Persistent/Audio/AudioPackage/Windows/English"),
                    ("ja-jp", "Japanese", "StarRail_Data/Persistent/Audio/AudioPackage/Windows/Japanese"),
                    ("ko-kr", "Korean", "StarRail_Data/Persistent/Audio/AudioPackage/Windows/Korean")]
        case .zenlessZoneZero:
            return [("zh-cn", "Chinese", "ZenlessZoneZero_Data/StreamingAssets/Audio/Windows/Full/Cn"),
                    ("en-us", "English(US)", "ZenlessZoneZero_Data/StreamingAssets/Audio/Windows/Full/En"),
                    ("ja-jp", "Japanese", "ZenlessZoneZero_Data/StreamingAssets/Audio/Windows/Full/Jp"),
                    ("ko-kr", "Korean", "ZenlessZoneZero_Data/StreamingAssets/Audio/Windows/Full/Kr")]
        case .petitPlanet: return []
        }
    }
}
