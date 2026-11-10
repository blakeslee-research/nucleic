import AppKit
import HydrangeaCore
import NucleicCore
import Observation
import OSLog
import ServiceManagement
import SwiftUI

/// Keeps this Mac's Hydrangea node online without a Nucleic window.
///
/// The node lives inside the app process (it shares the store, key custody and lock engine with
/// the UI), so "background service" means keeping *that process* resident rather than running a
/// second daemon against the same store. Three pieces:
///
/// - **Stay resident.** With ``enabledKey`` on (the default), closing the last window drops the app
///   to an accessory process — no Dock icon, a menu-bar item instead — and the node keeps serving.
///   ⌘Q still quits for real.
/// - **Start at login.** An opt-in `SMAppService` launch agent (bundled by `package-app.sh` under
///   `Contents/Library/LaunchAgents`) starts the app with ``launchArgument`` at login, windowless.
///   Its `KeepAlive { SuccessfulExit = false }` relaunches it after a crash; a normal quit exits 0
///   and is left alone.
/// - **One process.** Registering the agent loads it immediately, which would start a second copy
///   of an already-running app. ``exitIfDuplicateBackgroundLaunch()`` makes that copy exit before it
///   opens the store.
enum BackgroundService {
    /// Keep running (as a menu-bar item) after the last window closes. On by default: Hydrangea is
    /// always-on, and a Mac that drops off the mesh whenever its window closes isn't.
    static let enabledKey = "nucleic.background.enabled"
    /// The argument the login agent passes; a launch carrying it starts without a window.
    static let launchArgument = "--background"

    static var isEnabled: Bool { isEnabled(in: .standard) }

    static func isEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? true
    }

    static let isBackgroundLaunch = CommandLine.arguments.contains(launchArgument)

    /// `xyz.blakeslee.nucleic.background.<channel>`, matching the plist `package-app.sh` writes —
    /// the channel is the last component of the bundle ID, so dev/canary/release agents coexist.
    static var agentPlistName: String? {
        guard let bundleID = Bundle.main.bundleIdentifier,
            let channel = bundleID.split(separator: ".").last
        else { return nil }
        return "xyz.blakeslee.nucleic.background.\(channel).plist"
    }

    /// Exit a login-agent launch that found this app already running, before it touches the store.
    /// Exits 0 so the agent's `KeepAlive { SuccessfulExit = false }` doesn't respawn it.
    static func exitIfDuplicateBackgroundLaunch() {
        guard isBackgroundLaunch, let bundleID = Bundle.main.bundleIdentifier else { return }
        let me = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != me && !$0.isTerminated }
        if !others.isEmpty { exit(0) }
    }

    /// Whether `window` is one the user works in — as opposed to the menu-bar item's own window,
    /// panels, and popovers, none of which should keep a Dock icon around.
    @MainActor
    static func isUserWindow(_ window: NSWindow) -> Bool {
        window.isVisible && window.canBecomeMain && !(window is NSPanel)
    }

    /// Bring the app forward, showing a main window (opening one through `openWindow` if none).
    @MainActor
    static func showMainWindow(openWindow: () -> Void) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        if let window = NSApp.windows.first(where: {
            $0.canBecomeMain && $0.identifier?.rawValue.hasPrefix(NucleicApp.mainWindowID) == true
        }) {
            window.makeKeyAndOrderFront(nil)
        } else {
            openWindow()
        }
    }
}

/// Background mode's on/off as the menu-bar item sees it.
///
/// `NucleicApp` holds this rather than an `@AppStorage`, and the binding it hands
/// `MenuBarExtra(isInserted:)` drops writes. On macOS 27.2, each app-scene update sets the status
/// item's `isVisible`, SwiftUI's own KVO observer of that property writes the value it just set
/// back through `isInserted`, and an `@AppStorage` binding writes UserDefaults even when the value
/// is unchanged. SwiftUI invalidates every `@AppStorage` holder on any UserDefaults change,
/// whatever the key, so the write re-ran the App's scenes, which set `isVisible` again. That cycle
/// never returns to the run loop: Canary 0.9.1 (1012) froze at launch with the main thread pinned,
/// ~2 GB of footprint in three minutes, and hydration (main-actor work) never ran.
///
/// So this mirrors the one key and publishes only when it changes. Settings stays the only writer.
/// Removing the icon from the menu bar (⌘-drag, System Settings, a menu-bar manager) hides it
/// without turning background mode off.
@MainActor
final class BackgroundModeSetting: ObservableObject {
    @Published private(set) var isEnabled: Bool
    private let defaults: UserDefaults
    private var observer: NSObjectProtocol?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isEnabled = BackgroundService.isEnabled(in: defaults)
        observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            // Posted on whichever thread wrote, possibly mid-update; settle on the next turn.
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.refresh() }
            }
        }
    }

    func refresh() {
        let stored = BackgroundService.isEnabled(in: defaults)
        if stored != isEnabled { isEnabled = stored }
    }

    /// `MenuBarExtra(isInserted:)`'s binding: follows the setting, ignores SwiftUI's write-back.
    var menuBarItemInserted: Binding<Bool> {
        let isEnabled = isEnabled
        return Binding(get: { isEnabled }, set: { _ in })
    }
}

/// Login-agent registration state, mirrored for Settings. `SMAppService` calls are synchronous
/// `smd` XPC, so every status read and (un)registration runs off the main actor (see
/// `PowerHelperClient` for the same pattern and the `.notFound`-before-first-register caveat).
@MainActor
@Observable
final class BackgroundLoginAgent {
    enum State: Equatable {
        case notRegistered
        case requiresApproval
        case enabled
        /// No bundled agent plist — an unpackaged (`swift run`) build.
        case unavailable
        case failed(String)
    }

    static let shared = BackgroundLoginAgent()

    private(set) var state: State = .notRegistered

    private init() {}

    var isOn: Bool { state == .enabled || state == .requiresApproval }

    func refresh() async {
        state = await Self.run { service in Self.map(service.status) }
    }

    func setEnabled(_ enabled: Bool) async {
        state = await Self.run { service in
            do {
                if enabled {
                    try service.register()
                } else if service.status != .notRegistered {
                    try await service.unregister()
                }
                return Self.map(service.status)
            } catch {
                return .failed(error.localizedDescription)
            }
        }
    }

    func openApprovalSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private nonisolated static func run(
        _ body: @escaping @Sendable (SMAppService) async -> State
    ) async -> State {
        guard let plist = BackgroundService.agentPlistName,
            Bundle.main.bundleURL.pathExtension == "app"
        else { return .unavailable }
        return await Task.detached(priority: .utility) {
            await body(SMAppService.agent(plistName: plist))
        }.value
    }

    private nonisolated static func map(_ status: SMAppService.Status) -> State {
        switch status {
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        // Before the first register() a bundled agent often reads `.notFound`; both mean "off".
        case .notRegistered, .notFound: .notRegistered
        @unknown default: .notRegistered
        }
    }
}

/// Switches the activation policy with the user's windows: `.regular` (Dock icon, main menu) while
/// any is open, `.accessory` (menu-bar item only) once the last one closes — if background mode is on.
@MainActor
final class BackgroundPresence {
    static let shared = BackgroundPresence()

    private var observers: [NSObjectProtocol] = []

    private init() {}

    func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { note in
            guard let window = note.object as? NSWindow else { return }
            MainActor.assumeIsolated {
                if BackgroundService.isUserWindow(window) {
                    NSApp.setActivationPolicy(.regular)
                }
            }
        })
        observers.append(center.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: .main
        ) { _ in
            // The closing window is still listed (and visible) during willClose; decide a turn later.
            DispatchQueue.main.async {
                MainActor.assumeIsolated { BackgroundPresence.shared.settle() }
            }
        })
    }

    /// Drop to an accessory process when background mode is on and no user window remains.
    func settle() {
        guard BackgroundService.isEnabled,
            !NSApp.windows.contains(where: BackgroundService.isUserWindow)
        else { return }
        NSApp.setActivationPolicy(.accessory)
    }
}

/// App-level delegate: keeps the process alive with no windows, and starts a login-agent launch
/// windowless. Launch hydration itself runs from `AppBootstrap`, not from a window's `.task`, so it
/// happens whether or not a window ever appears.
@MainActor
final class NucleicAppDelegate: NSObject, NSApplicationDelegate {
    /// Set by `NucleicApp.init` once the store exists; the delegate starts hydration from it.
    static var launchHandler: (@MainActor () -> Void)?

    func applicationWillFinishLaunching(_ notification: Notification) {
        if BackgroundService.isBackgroundLaunch {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The host-wide git cap (node tenancy §3.11, T0): the app and a same-user `hydrangead`
        // share one budget of gated git children through `~/.hydrangea/run/git-slots`. Real app
        // only (tests never run this delegate), and before the launch handler starts any git work.
        // `maxWait` 2 s, not the daemon's 10 s: a full host cap (a busy same-user daemon) may slow
        // one app git call by at most that before it runs on the in-process gate alone, and node
        // start and the UI are behind those calls. Alone on the Mac the app never waits: its own
        // six-slot gate admits no more children than the cap's six slots. Slow waits and fallbacks
        // are logged (`git host cap: waited …`, category git, at most once per 10 s).
        GitRunner.setHostCapNoticeSink { line in
            Logger(subsystem: "com.nucleic", category: "git").notice("\(line, privacy: .public)")
        }
        HydrangeaHostGitCap.configureShared(
            HydrangeaHostGitCap(
                directory: HydrangeaHostGitCap.defaultDirectory(),
                limit: GitRunner.maxConcurrentSpawns,
                maxWait: 2))
        BackgroundPresence.shared.start()
        Self.launchHandler?()
        Self.launchHandler = nil
        Task { await BackgroundLoginAgent.shared.refresh() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Set by `AppBootstrap`: shuts the MCP bridge down and flushes the Hydrangea usage accounts,
    /// the latter bounded by its own timeout.
    static var terminationFlush: (@MainActor () async -> (completed: Bool, elapsed: Duration))?
    /// Whether a terminate has begun the flush above; the `willTerminate` observer reads it so the
    /// bridge is not shut down twice.
    static var terminationFlushStarted = false
    private static let terminationLog = Logger(subsystem: "com.nucleic", category: "termination")

    /// Quit waits for the usage flush instead of racing it from `willTerminate`: that handler can
    /// neither wait (a nested run loop does not drain the main queue when quit began inside a
    /// main-queue block, and every step of the flush needs the main actor) nor be skipped.
    /// `.terminateLater` returns control to the run loop, which does service the main actor. The
    /// reply is always sent within ~2 s — by the flush finishing or by the deadline — so a relaunch
    /// (`AppRelaunch` starts the new instance after 1 s) is never held up.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // A second terminate while one is in flight rides on the first's reply.
        if Self.terminationFlushStarted { return .terminateLater }
        guard let flush = Self.terminationFlush else { return .terminateNow }
        Self.terminationFlushStarted = true
        var replied = false
        let reply: @MainActor (String) -> Void = { message in
            guard !replied else { return }
            replied = true
            Self.terminationLog.notice("usage flush: \(message, privacy: .public)")
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        let clock = ContinuousClock()
        let start = clock.now
        Task { @MainActor in
            let result = await flush()
            if result.completed {
                reply("done in \(Int(result.elapsed / .milliseconds(1))) ms")
            } else {
                reply("timed out")
            }
        }
        // Backstop: the flush is itself capped at 2 s, but nothing here may hold the quit past it
        // even if the bridge or the runtime hop wedges.
        Task { @MainActor in
            try? await clock.sleep(until: start.advanced(by: .milliseconds(2200)))
            reply("timed out")
        }
        return .terminateLater
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        // Returning true lets SwiftUI open a fresh main window when none is visible.
        NSApp.setActivationPolicy(.regular)
        return true
    }
}

/// The background-mode menu-bar item: node status, a way back into the app, and a real quit.
struct BackgroundMenuBarContent: View {
    @Environment(AppStore.self) private var store
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(statusLine)
        Divider()
        Button("Open Nucleic") {
            BackgroundService.showMainWindow { openWindow(id: NucleicApp.mainWindowID) }
        }
        SettingsLink { Text("Settings…") }
            .keyboardShortcut(",", modifiers: .command)
        Divider()
        Button("Quit Nucleic") { NSApp.terminate(nil) }
            .keyboardShortcut("q", modifiers: .command)
    }

    private var statusLine: String {
        if store.syncRunning {
            let connected = store.meshPeers.filter(\.connected).count
            return connected == 1
                ? "Hydrangea online · 1 device connected"
                : "Hydrangea online · \(connected) devices connected"
        }
        return store.syncStartInFlight ? "Hydrangea starting…" : "Hydrangea offline"
    }
}

/// Closes the window SwiftUI opens at launch when the launch came from the login agent. SwiftUI
/// always materializes a `WindowGroup` window on launch; this catches exactly that one, once.
struct InitialWindowSuppressor: NSViewRepresentable {
    @MainActor private static var pending = BackgroundService.isBackgroundLaunch

    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, InitialWindowSuppressor.pending else { return }
            InitialWindowSuppressor.pending = false
            window.orderOut(nil)
            DispatchQueue.main.async { window.close() }
        }
    }
}
