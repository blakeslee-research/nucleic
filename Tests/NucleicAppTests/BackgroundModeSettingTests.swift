import Combine
import Foundation
import Testing

@testable import NucleicApp

/// `BackgroundModeSetting` is what keeps the menu-bar item from re-running the App's scenes
/// forever on macOS 27.2 (the Canary 0.9.1 (1012) launch freeze). SwiftUI writes `isInserted`
/// back on every scene update, so these pin the two halves of the fix: that write-back never
/// reaches UserDefaults, and the App only hears about real changes to the setting.
@MainActor
struct BackgroundModeSettingTests {
    @Test func menuBarItemBindingNeverWritesTheSetting() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let setting = BackgroundModeSetting(defaults: defaults)
        let inserted = setting.menuBarItemInserted

        // The echo SwiftUI sends after setting `isVisible`, then a removal from the menu bar.
        inserted.wrappedValue = true
        inserted.wrappedValue = false

        #expect(defaults.object(forKey: BackgroundService.enabledKey) == nil)
        #expect(setting.isEnabled)
        #expect(inserted.wrappedValue)
    }

    @Test func publishesOnlyWhenTheStoredValueChanges() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let setting = BackgroundModeSetting(defaults: defaults)
        var publishes = 0
        let subscription = setting.objectWillChange.sink { _ in publishes += 1 }
        defer { subscription.cancel() }

        // Rewriting the default, and any write to another key, must not re-run the App's scenes.
        defaults.set(true, forKey: BackgroundService.enabledKey)
        defaults.set(42, forKey: "unrelated")
        setting.refresh()
        #expect(publishes == 0)

        defaults.set(false, forKey: BackgroundService.enabledKey)
        setting.refresh()
        setting.refresh()
        #expect(publishes == 1)
        #expect(!setting.isEnabled)
        #expect(!setting.menuBarItemInserted.wrappedValue)
    }

    @Test func followsTheSettingsToggle() async throws {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let setting = BackgroundModeSetting(defaults: defaults)

        // Settings writes through `@AppStorage`; the change notification brings the menu bar along.
        defaults.set(false, forKey: BackgroundService.enabledKey)
        for _ in 0..<200 where setting.isEnabled {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!setting.isEnabled)
    }

    private func isolatedDefaults() -> (UserDefaults, String) {
        let suite = "BackgroundModeSettingTests.\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }
}
