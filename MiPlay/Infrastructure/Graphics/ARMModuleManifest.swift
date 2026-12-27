import Foundation
import Darwin

/// SHA-256 of the replacement files in the source bundle. The driver build
/// scripts refresh only their own entries via Tools/WineCompatibility/arm_modules.py.
nonisolated enum ARMModuleManifest {
    private static let checksums = [
        "cxpreview/dinput8.dll": "120c48d0baefe11de6bf25f3314c7483b676b7d7798179afe20a2146abd95978",
        "cxpreview/mmdevapi.dll": "51de2e8f5889839f628ea1675aca3f7e6a2fb26c2d8428c4f90220a4112d5d6f",
        "cxpreview/winebus.so": "16056c155833ab381a5f503000371b142265ecf1ae31955648bfbafe1710f85f",
        "cxpreview/winebus.sys": "b724254e2c289b1b93de2c14151197e3a09a63500cbd25fba058431b2bbe8010",
        "cxpreview/winecoreaudio.so": "82ab6dc8671ce330f3a5d7004dcd43de98f9b8b68fa0366b155e1a38a43478bc",
        "dinput8.dll": "e07e0478584a57e9453a77db42aed0fd9f4c6e16f3be695f84d3a3e286048bb8",
        "kernelbase.dll": "ffd2ff6bde54f2864977d7db6d1d6cdc69e2cefbc9320c661e9ead2eab339d48",
        "mmdevapi.dll": "d7efc7523a83ddafa255b2d1340177a4a8867ec2cfaf8d328fa70942999c1b91",
        "winebus.so": "f43d4bc006f60be7c23554401f1a40a92774356d903dbd093dd5318bb65003c8",
        "winebus.sys": "42388d5945b4742454eb3b6f60d0d9be2a012652911a45bf6735d73068d6205f",
        "winecoreaudio.so": "6bb0db55c4de09ab7d27358fdc4279bbd720146ce4e2de728dfc64a277664b2c",
        "winemac.so": "488a593a6bd4904d7a24846b2a27d4abc7518ad30cbd1a92247ed7dad409ab23",
    ]

    /// Verify the copy that will actually be renamed, not a previous read
    /// of its source. The caller owns the private staging directory.
    static func copyVerified(_ source: URL, as name: String, to destination: URL) throws {
        let limit = name == "winemac.so" ? 2 << 20 : 8 << 20
        var info = stat()
        guard let expected = checksums[name], lstat(source.path, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_size > 0, info.st_size <= limit else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try FileManager.default.copyItem(at: source, to: destination)
        do {
            let data = try ExperimentalDXMTComponentStore.regularData(destination, maximumSize: limit)
            guard ExperimentalDXMTComponentStore.digest(data) == expected else { throw CocoaError(.fileReadCorruptFile) }
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }
}
