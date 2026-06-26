import SwiftUI
import Combine
import Sparkle

/// Sparkle auto-update glue for the directly-distributed (non-App-Store) macOS builds.
///
/// The updater is driven entirely by the Info.plist keys injected at packaging time
/// (`scripts/package-app.sh`): `SUFeedURL` (per channel) and `SUPublicEDKey`. When those are
/// absent — a bare `swift run` dev build or the ad-hoc local channel — the updater is never
/// started and the "Check for Updates…" menu item hides itself, so nothing tries (and fails)
/// to reach a feed during development. Updates are delivered as the signed, notarized DMGs the
/// release pipeline publishes, described by the channel's appcast (see BUILD.md "Auto-update").
@MainActor
final class AppUpdater: ObservableObject {
    /// True when this build embeds an appcast feed (a packaged beta/rc/stable). Gates both
    /// starting the updater and showing the menu command.
    let isConfigured: Bool

    /// Mirrors `SPUUpdater.canCheckForUpdates` so the menu item disables itself while a check
    /// is already in flight or the updater isn't ready.
    @Published private(set) var canCheckForUpdates = false

    private let controller: SPUStandardUpdaterController?

    init() {
        isConfigured = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil
        guard isConfigured else {
            controller = nil
            return
        }
        // startingUpdater: true schedules background checks per SUEnableAutomaticChecks; nil
        // delegates use Sparkle's standard UI driver (its own update/restart prompts).
        let controller = SPUStandardUpdaterController(
            startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        self.controller = controller
        controller.updater.publisher(for: \.canCheckForUpdates)
            .receive(on: RunLoop.main)
            .assign(to: &$canCheckForUpdates)
    }

    /// Trigger a user-initiated update check (backs the "Check for Updates…" menu item).
    func checkForUpdates() { controller?.updater.checkForUpdates() }
}
