import SwiftUI
import Combine
import Sparkle

/// Sparkle auto-update glue for the directly-distributed (non-App-Store) macOS builds, driven by a
/// fully custom, *headless* user driver so updates never open one of Sparkle's stock windows.
///
/// There are two surfaces, and they share one updater:
///   • **Background updates → sidebar banner.** A scheduled check that finds an update parks the
///     decision (we hold Sparkle's reply) and publishes `sidebar`, which lights an unobtrusive
///     strip at the top of the sidebar (`UpdateSidebarBanner`). One click downloads and relaunches
///     into the new version — no window at any step.
///   • **Manual "Check for Updates…" → Settings ▸ General.** A user-initiated check publishes
///     `manual` (checking / up-to-date / found / downloading / error) for an inline row in the
///     General tab. A manual check never touches the sidebar.
///
/// The updater only runs when the build embeds an appcast feed (`SUFeedURL`, injected per channel
/// by `scripts/package-app.sh`). A bare `swift run` dev build or the ad-hoc local channel ships no
/// feed, so the updater is never started and both surfaces stay hidden — nothing tries (and fails)
/// to reach a feed during development. Updates are delivered as the signed, notarized DMGs the
/// release pipeline publishes, described by the channel's appcast (see BUILD.md "Auto-update").
@MainActor
final class AppUpdater: NSObject, ObservableObject, SPUUserDriver {
    /// The sidebar banner's state (background-discovered updates only). `.none` ⇒ no banner.
    enum SidebarState: Equatable {
        case none
        case available(version: String)
        /// Downloading/extracting. `fraction == 0` renders as an indeterminate "Updating…".
        case downloading(fraction: Double)
        case relaunching
    }

    /// The Settings ▸ General "Updates" row state (user-initiated checks only).
    enum ManualState: Equatable {
        case idle
        case checking
        case upToDate
        case found(version: String)
        case downloading(fraction: Double)
        case error(String)
    }

    /// Which surface the user accepted the in-flight install from, so progress/relaunch callbacks
    /// (which carry no `userInitiated` flag) update the right published state.
    private enum Surface { case sidebar, settings }

    /// True when this build embeds an appcast feed (a packaged canary/beta/rc/stable). Gates starting the
    /// updater and showing either surface.
    let isConfigured: Bool

    /// Drives the sidebar banner.
    @Published private(set) var sidebar: SidebarState = .none
    /// Drives the Settings ▸ General "Updates" row.
    @Published private(set) var manual: ManualState = .idle
    /// Mirrors `SPUUpdater.canCheckForUpdates` so the Settings button disables itself while a check
    /// is already in flight or the updater isn't ready.
    @Published private(set) var canCheckForUpdates = false

    private var updater: SPUUpdater?
    private var cancellables: Set<AnyCancellable> = []

    /// Sparkle's pending decision from `showUpdateFound`, held until the user clicks to update.
    private var updateReply: ((SPUUserUpdateChoice) -> Void)?
    /// Where the active install is being shown, set when the user accepts.
    private var activeSurface: Surface?
    /// Download accounting for a determinate progress fraction.
    private var expectedLength: UInt64 = 0
    private var receivedLength: UInt64 = 0

    override init() {
        isConfigured = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil
        super.init()
        guard isConfigured else { return }
        // We are the user driver, so Sparkle routes every interaction through this object's
        // SPUUserDriver methods instead of opening its standard windows.
        let updater = SPUUpdater(
            hostBundle: .main, applicationBundle: .main, userDriver: self, delegate: nil)
        self.updater = updater
        do {
            // Schedules background checks per SUEnableAutomaticChecks; surfaces found updates
            // through `showUpdateFound...` below.
            try updater.start()
            // Sparkle's *scheduled* background check only fires once SUScheduledCheckInterval has
            // elapsed since the last check (24h by default; 1h only on canary), so a freshly
            // launched app could sit for up to a day before an available update ever lights the
            // sidebar banner. Force one background check on launch so the banner appears promptly.
            // Sparkle recommends doing this immediately after `start()` and only when automatic
            // checks are enabled; the found update routes through `showUpdateFound` with
            // `userInitiated == false` → the sidebar banner, exactly like a scheduled check, and
            // the normal schedule still covers long-running sessions.
            if updater.automaticallyChecksForUpdates {
                updater.checkForUpdatesInBackground()
            }
        } catch {
            // A misconfigured feed shouldn't take down the app — just leave the updater dormant.
            self.updater = nil
            return
        }
        updater.publisher(for: \.canCheckForUpdates)
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.canCheckForUpdates = $0 }
            .store(in: &cancellables)
    }

    // MARK: - User intents

    /// The version string of an update that's found and ready to install — discovered by either a
    /// manual check (`manual == .found`) or a background check (`sidebar == .available`) — or `nil`
    /// when none is pending. Lets the Settings ▸ General button flip from "Check for Updates…" to
    /// "Update Now" for *any* known-available update, including one first surfaced by the sidebar
    /// banner, instead of sitting grayed out while that update waits in the sidebar.
    var availableUpdateVersion: String? {
        if case .found(let version) = manual { return version }
        if case .available(let version) = sidebar { return version }
        return nil
    }

    /// Backs the Settings ▸ General "Check for Updates…" button.
    func checkForUpdates() { updater?.checkForUpdates() }

    /// Backs the sidebar banner: accept the parked background update and start installing.
    func installSidebarUpdate() {
        guard case .available = sidebar, let reply = updateReply else { return }
        // Unattended path: a background-discovered update must not start an install Sparkle will
        // block the main thread on (administrator authorization). The reply stays parked, so
        // Settings ▸ "Update Now" can still install with the user present.
        guard refuseUnattendedInstallIfFolderNotWritable() else { return }
        updateReply = nil
        activeSurface = .sidebar
        sidebar = .downloading(fraction: 0)
        reply(.install)
    }

    /// Backs the Settings "Update Now" button. Installs whichever update is ready — one a manual
    /// check found (`manual == .found`) or one a background check surfaced in the sidebar
    /// (`sidebar == .available`) — and shows progress inline in the Settings row. A
    /// background-discovered update's sidebar banner is cleared, since the install is now tracked
    /// here.
    func installUpdateFromSettings() {
        guard availableUpdateVersion != nil, let reply = updateReply else { return }
        updateReply = nil
        activeSurface = .settings
        sidebar = .none
        manual = .downloading(fraction: 0)
        reply(.install)
    }

    /// Shown (and logged) when an unattended install is refused because the app can't be replaced
    /// without administrator authorization.
    private static let installNeedsAdministratorMessage =
        "update: install needs an administrator (app folder not writable); not installing automatically"

    /// True when both the app bundle and its parent folder are writable by the current user.
    private static func appFolderIsWritable() -> Bool {
        let bundle = Bundle.main.bundleURL
        let parent = bundle.deletingLastPathComponent()
        return access(bundle.path, W_OK) == 0 && access(parent.path, W_OK) == 0
    }

    /// Guard for the unattended install paths. Returns true when it is fine to install; otherwise
    /// logs one line, surfaces the same sentence in the Settings update row, and returns false.
    private func refuseUnattendedInstallIfFolderNotWritable() -> Bool {
        guard !Self.appFolderIsWritable() else { return true }
        NSLog("%@", Self.installNeedsAdministratorMessage)
        manual = .error(Self.installNeedsAdministratorMessage)
        return false
    }

    // MARK: - Progress routing

    private func setProgress(_ fraction: Double) {
        switch activeSurface {
        case .sidebar: sidebar = .downloading(fraction: fraction)
        case .settings: manual = .downloading(fraction: fraction)
        case nil: break
        }
    }

    private func resetActive() {
        activeSurface = nil
        updateReply = nil
        expectedLength = 0
        receivedLength = 0
    }

    // MARK: - SPUUserDriver

    func show(
        _ request: SPUUpdatePermissionRequest,
        reply: @escaping (SUUpdatePermissionResponse) -> Void
    ) {
        // SUEnableAutomaticChecks is set in Info.plist, so Sparkle won't normally ask — but answer
        // sensibly if it ever does: keep automatic checks on, send no system profile.
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        // Only ever a manual check (Settings button) reaches here.
        manual = .checking
    }

    func showUpdateFound(
        with appcastItem: SUAppcastItem,
        state: SPUUserUpdateState,
        reply: @escaping (SPUUserUpdateChoice) -> Void
    ) {
        // Information-only updates can't be installed; just dismiss (rare, used as a kill switch).
        guard !appcastItem.isInformationOnlyUpdate else {
            reply(.dismiss)
            if state.userInitiated { manual = .idle }
            return
        }
        // Park the decision — don't reply until the user clicks. Route by who asked.
        updateReply = reply
        let version = appcastItem.displayVersionString
        if state.userInitiated {
            manual = .found(version: version)
        } else {
            sidebar = .available(version: version)
        }
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}

    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}

    func showUpdateNotFoundWithError(_ error: Error) async {
        // Only a manual check surfaces "no update"; tell the user they're current.
        manual = .upToDate
    }

    func showUpdaterError(_ error: Error) async {
        if activeSurface == .sidebar {
            sidebar = .none
        } else {
            manual = .error("Update failed: \(error.localizedDescription)")
        }
        resetActive()
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        expectedLength = 0
        receivedLength = 0
        setProgress(0)
    }

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        expectedLength = expectedContentLength
        receivedLength = 0
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        receivedLength += length
        guard expectedLength > 0 else { return }
        setProgress(min(1, Double(receivedLength) / Double(expectedLength)))
    }

    func showDownloadDidStartExtractingUpdate() {
        // Flip to indeterminate while extracting/installing.
        setProgress(0)
    }

    func showExtractionReceivedProgress(_ progress: Double) {
        setProgress(progress)
    }

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        // No second prompt — go straight to install + relaunch. Anything but a Settings-initiated
        // install is unattended here (including an automatic download with no surface): refuse
        // rather than let Sparkle wait for administrator authorization on the main queue.
        if activeSurface != .settings, !refuseUnattendedInstallIfFolderNotWritable() {
            reply(.dismiss)
            return
        }
        if activeSurface == .sidebar { sidebar = .relaunching }
        reply(.install)
    }

    func showInstallingUpdate(
        withApplicationTerminated applicationTerminated: Bool,
        retryTerminatingApplication: @escaping () -> Void
    ) {
        // Headless: the app is about to quit and relaunch into the new version. Nothing to show.
        if activeSurface == .sidebar { sidebar = .relaunching }
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool) async {
        // Reached only if the updater process outlives the app, which it doesn't here.
    }

    func dismissUpdateInstallation() {
        // Sparkle is tearing the session down (finished or aborted). Clear both surfaces.
        if activeSurface == .sidebar { sidebar = .none }
        if activeSurface == .settings, case .downloading = manual { manual = .idle }
        resetActive()
    }
}
