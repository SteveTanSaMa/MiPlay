import Foundation

/// Makes the password-mask glyphs available to Windows font discovery in a
/// managed game prefix, including existing prefixes started after an update.
nonisolated enum WinePasswordFont {
    private static let filename = "SourceHanSansCN-Regular.otf"
    private static let installedFilename = "MiPlay-SourceHanSansCN-Regular.otf"
    private static let family = "Source Han Sans CN"

    static func install(in prefix: URL, assets: URL) throws -> Bool {
        let source = assets.appendingPathComponent("wine-fonts/\(filename)")
        let fonts = prefix.appendingPathComponent("drive_c/windows/Fonts", isDirectory: true)
        let destination = fonts.appendingPathComponent(installedFilename)
        try WineGameEnvironmentStorage.requireUnaliased(fonts, beneath: prefix)
        try WineGameEnvironmentStorage.requireUnaliased(destination, beneath: prefix)

        let fileManager = FileManager.default
        if fileManager.contentsEqual(atPath: source.path, andPath: destination.path) { return false }
        let font = try Data(contentsOf: source, options: .mappedIfSafe)
        try fileManager.createDirectory(at: fonts, withIntermediateDirectories: true)
        try font.write(to: destination, options: .atomic)
        return true
    }

    /// DirectWrite reads the Windows font registration. Wine also consults
    /// its replacement list when the legacy Windows font family is absent.
    static func missingRegistrationCommands(in prefix: URL) -> [[String]] {
        let fonts = #"Software\Microsoft\Windows NT\CurrentVersion\Fonts"#
        let replacements = #"Software\Wine\Fonts\Replacements"#
        let values = [
            (file: "system.reg", hive: "HKLM", key: fonts, name: "\(family) (OpenType)", value: installedFilename),
            (file: "user.reg", hive: "HKCU", key: replacements, name: "MS UI Gothic", value: family)
        ]
        return values.compactMap { entry in
            let url = prefix.appendingPathComponent(entry.file)
            let content = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            let section = "[\(entry.key.replacingOccurrences(of: "\\", with: "\\\\"))]"
            let namePrefix = "\"\(entry.name)\"="
            var inSection = false
            for line in content.split(whereSeparator: \.isNewline) {
                if line.hasPrefix("[") {
                    inSection = line.lowercased().hasPrefix(section.lowercased())
                } else if inSection, line.lowercased().hasPrefix(namePrefix.lowercased()) {
                    return nil // User-provided font registrations take precedence.
                }
            }
            return ["reg", "add", "\(entry.hive)\\\(entry.key)", "/v", entry.name,
                    "/t", "REG_SZ", "/d", entry.value, "/f"]
        }
    }
}
