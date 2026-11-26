import AppKit
import Observation
import XCTest
@testable import MiPlay

@preconcurrency @MainActor final class MiPlayCoreTests: XCTestCase {
    func testAppBundlesEverySupportedLanguage() throws {
        let settingsTitles = [
            "zh-Hans": "设置",
            "en": "Settings",
            "ja": "設定",
            "ko": "설정",
            "fr": "Réglages"
        ]
        XCTAssertEqual(Set(L10n.supportedLanguages), Set(settingsTitles.keys))
        XCTAssertEqual(Bundle.main.developmentLocalization, "zh-Hans")
        let currentLanguage = try XCTUnwrap(Bundle.main.preferredLocalizations.first)
        XCTAssertEqual(L10n.selectedLanguage, currentLanguage)
        XCTAssertEqual(L10n.text("设置"), settingsTitles[currentLanguage])

        for (language, title) in settingsTitles {
            let resourceURL = try XCTUnwrap(Bundle.main.url(forResource: language, withExtension: "lproj"))
            let bundle = try XCTUnwrap(Bundle(url: resourceURL))
            XCTAssertEqual(bundle.localizedString(forKey: "设置", value: "", table: nil), title, language)

            let format = bundle.localizedString(forKey: "磁盘空间不足，需要至少 %@", value: "", table: nil)
            let detail = String(format: format, locale: Locale(identifier: language), arguments: ["8 GB"])
            XCTAssertTrue(detail.contains("8 GB"), language)
        }
    }

    func testAppLanguageUpdatesTranslationsAndInvalidatesObserversImmediately() throws {
        let suite = "MiPlay.LanguageTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let initialLanguage = L10n.selectedLanguage
        defer {
            L10n.setLanguage(initialLanguage, defaults: defaults)
            defaults.removePersistentDomain(forName: suite)
        }

        L10n.setLanguage("en", defaults: defaults)
        let progress = LibraryViewModel.LaunchProgress(phase: "已提交，等待执行", progress: nil)
        let initialPhase = progress.phase
        let observedChange = ObservationFlag()
        withObservationTracking {
            XCTAssertEqual(L10n.text("设置"), "Settings")
        } onChange: {
            observedChange.mark()
        }

        L10n.setLanguage("fr", defaults: defaults)

        XCTAssertTrue(observedChange.isSet)
        XCTAssertEqual(L10n.locale.language.languageCode?.identifier, "fr")
        XCTAssertEqual(L10n.text("设置"), "Réglages")
        XCTAssertEqual(progress.phase, L10n.text("已提交，等待执行"))
        XCTAssertNotEqual(progress.phase, initialPhase)
        XCTAssertEqual(L10n.text("磁盘空间不足，需要至少 %@", "8 GB"), "Espace disque insuffisant. Au moins 8 GB sont nécessaires.")
        XCTAssertEqual(defaults.stringArray(forKey: "AppleLanguages"), ["fr"])

        L10n.setLanguage("unsupported", defaults: defaults)
        XCTAssertEqual(L10n.selectedLanguage, "fr")
        XCTAssertEqual(defaults.stringArray(forKey: "AppleLanguages"), ["fr"])

        L10n.setLanguage("ja", defaults: defaults)
        XCTAssertEqual(L10n.text("设置"), "設定")
    }

    func testAppLanguageUpdatesExistingSettingsMenuItem() throws {
        let appMenu = try XCTUnwrap(NSApp.mainMenu?.items.first?.submenu)
        let item = try XCTUnwrap(appMenu.items.first { $0.keyEquivalent == "," && $0.keyEquivalentModifierMask == .command })
        let suite = "MiPlay.LanguageMenuTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let initialLanguage = L10n.selectedLanguage
        defer {
            L10n.setLanguage(initialLanguage, defaults: defaults)
            defaults.removePersistentDomain(forName: suite)
        }
        for (code, title) in [("en", "Settings…"), ("fr", "Réglages…")] {
            L10n.setLanguage(code, defaults: defaults)
            XCTAssertEqual(item.title, title, code)
        }
    }
}
