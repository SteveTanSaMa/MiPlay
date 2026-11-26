import Foundation
import Observation
import Synchronization

enum L10n {
    nonisolated static let languageDidChange = Notification.Name("MiPlayLanguageDidChange")
    nonisolated static let languages: [(code: String, name: String)] = [
        ("zh-Hans", "简体中文"),
        ("en", "English"),
        ("ja", "日本語"),
        ("ko", "한국어"),
        ("fr", "Français"),
    ]
    nonisolated static let supportedLanguages = languages.map(\.code)

    nonisolated static var selectedLanguage: String { selection.code }
    nonisolated static var locale: Locale { Locale(identifier: selectedLanguage) }

    nonisolated private static let selection = LanguageSelection(code: {
        let preferences = UserDefaults.standard.stringArray(forKey: "AppleLanguages") ?? Locale.preferredLanguages
        let fallback = Bundle.main.developmentLocalization ?? "zh-Hans"
        return Bundle.preferredLocalizations(from: supportedLanguages, forPreferences: preferences + [fallback]).first
            ?? fallback
    }())

    nonisolated private static let bundles = Dictionary(uniqueKeysWithValues: supportedLanguages.compactMap { code -> (String, Bundle)? in
        guard let url = Bundle.main.url(forResource: code, withExtension: "lproj"),
              let bundle = Bundle(url: url) else { return nil }
        return (code, bundle)
    })

    @MainActor
    static func setLanguage(_ code: String, defaults: UserDefaults = .standard) {
        guard supportedLanguages.contains(code) else { return }
        defaults.set([code], forKey: "AppleLanguages")
        guard code != selectedLanguage else { return }
        selection.setCode(code)
        NotificationCenter.default.post(name: languageDidChange, object: nil)
    }

    nonisolated static func text(_ key: String, _ arguments: CVarArg...) -> String {
        let bundle = bundles[selectedLanguage] ?? .main
        let translation = bundle.localizedString(forKey: key, value: key, table: nil)
        guard !arguments.isEmpty else { return translation }
        return String(format: translation, locale: Locale.current, arguments: arguments)
    }

    // Views observe the selection and background tasks can read it safely.
    private nonisolated final class LanguageSelection: Observable, Sendable {
        private let registrar = ObservationRegistrar()
        private let storedCode: Mutex<String>

        init(code: String) {
            storedCode = Mutex(code)
        }

        var code: String {
            registrar.access(self, keyPath: \.code)
            return storedCode.withLock { $0 }
        }

        @MainActor
        func setCode(_ code: String) {
            registrar.withMutation(of: self, keyPath: \.code) {
                storedCode.withLock { $0 = code }
            }
        }
    }
}
