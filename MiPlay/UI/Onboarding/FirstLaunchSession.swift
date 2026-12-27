import Foundation
import Observation

/// Shared across launcher windows so a second window cannot start a second setup.
@MainActor @Observable
final class FirstLaunchSession {
    enum Phase: String {
        case choosingWine = "welcome" // Persisted by versions that showed a welcome page.
        case wineSetup, completed
    }

    private let defaults: UserDefaults
    private let preferenceKey = "firstLaunchGuide.phase"
    private(set) var phase: Phase?
    private(set) var needsBootConsole = false
    private(set) var isStartingSetup = false
    private(set) var setupError: String?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Keep the console visible long enough for the boot animation to read,
    /// then hold the finished transcript before revealing the library.
    func presentBootConsole(library: LibraryViewModel? = nil) async {
        guard needsBootConsole else { return }
        let clock = ContinuousClock()
        let started = clock.now
        let minimumVisible = Duration.milliseconds(1600)
        do {
            // Startup work may finish before or after the visible transcript.
            // Wait for it (or its first failure) before starting the final hold.
            while let library, library.isPreparingStartup, library.startupFailureDetail == nil {
                try await Task.sleep(for: .milliseconds(100))
            }
            let elapsed = started.duration(to: clock.now)
            if elapsed < minimumVisible {
                try await Task.sleep(for: minimumVisible - elapsed)
            }
            // Let the completed lines and blinking cursor breathe before the fade.
            try await Task.sleep(for: .milliseconds(900))
        } catch {
            return
        }
        needsBootConsole = false
    }

    /// Resolve the first screen before the window appears or startup tasks create AppData.
    func restore(from store: PersistenceStore) {
        guard phase == nil else { return }
        if let saved = defaults.string(forKey: preferenceKey), let phase = Phase(rawValue: saved) {
            self.phase = phase
        } else {
            move(to: store.exists("AppData") ? .completed : .choosingWine)
        }
        needsBootConsole = phase == .completed
    }

    func loadSelection(settings: SettingsViewModel) async {
        setupError = nil
        do {
            try await settings.loadFirstRunWineSelection()
        } catch {
            setupError = error.localizedDescription
        }
    }

    func prepareResources(settings: SettingsViewModel, library: LibraryViewModel) async {
        guard phase == .choosingWine || phase == .wineSetup, !isStartingSetup else { return }
        isStartingSetup = true
        defer { isStartingSetup = false }
        setupError = nil
        // If the original read failed, show the recovered selection for review.
        if settings.firstRunWineSelection == nil {
            await loadSelection(settings: settings)
            if phase == .choosingWine || setupError != nil { return }
        }
        do {
            try await settings.confirmFirstRunWineSelection()
        } catch {
            setupError = error.localizedDescription
            return
        }
        if phase == .choosingWine { move(to: .wineSetup) }
        if library.startupFailureDetail != nil {
            await library.retryStartupPreparation()
        } else {
            await library.initialize(forFirstLaunch: true)
        }
    }

    func finish(library: LibraryViewModel) {
        guard phase == .wineSetup, !library.isPreparingStartup else { return }
        switch library.firstRunMediaState {
        case .ready, .failed:
            move(to: .completed)
        case .waiting, .working:
            return
        }
    }

    private func move(to phase: Phase) {
        defaults.set(phase.rawValue, forKey: preferenceKey)
        self.phase = phase
    }
}
