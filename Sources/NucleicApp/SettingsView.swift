import SwiftUI
import AppKit
import UniformTypeIdentifiers
import NucleicCore
import NucleicLiveViews
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaContinuity
import HydrangeaNode

/// App settings. A source-list sidebar groups the panes into sections — Interface, Agents & AI,
/// Environments, Connectivity, Hydrangea — so the panel stays legible and keeps scaling as areas mature. It
/// replaces the original horizontal tab bar, which had run out of room at nine tabs (and dated from
/// when there were only a few). Each pane is a self-contained `Form`; the sidebar just picks which
/// one the detail column shows, and the choice is remembered across launches.
struct SettingsView: View {
    @AppStorage(AppAppearance.storageKey) private var appearanceRaw = AppAppearance.dark.rawValue
    @AppStorage(HighContrast.enabledKey) private var highContrast = false
    @AppStorage(AppTextSize.storageKey) private var textSizeRaw = AppTextSize.medium.rawValue
    @AppStorage(UltraGlass.enabledKey) private var ultraGlass = false
    /// Persists the last-open pane so reopening Settings returns you where you left off.
    @AppStorage("nucleic.settings.selectedPane") private var storedPane = SettingsPane.general.rawValue

    /// Starts unset so the first `onAppear` assignment restores `storedPane` — resolving it inline in
    /// the initializer would fight the sidebar's selection binding on first render.
    @State private var selection: SettingsPane?

    /// Whether the Settings window is emphasized, which decides how AppKit paints the sidebar's
    /// selected row (accent blue when it is, a pale gray when it isn't) — see `labelColor(for:)`.
    @Environment(\.controlActiveState) private var controlActiveState

    /// Pins the sidebar open: sets `canCollapse = false` on the AppKit split-view item so the column
    /// never collapses on its own when the window narrows (see `SidebarColumnController`). Paired with
    /// `.toolbar(removing: .sidebarToggle)` below, which drops the manual collapse button — together
    /// they make the sidebar impossible to hide.
    // The main-app sidebar is 321pt; Settings needs 30% less width (224.7pt).
    @State private var sidebarColumn = SidebarColumnController(
        fixedWidth: SidebarColumnController.defaultFixedWidth * 0.7)

    private var appearance: AppAppearance { AppAppearance(rawValue: appearanceRaw) ?? .dark }
    private var textSize: AppTextSize { AppTextSize(rawValue: textSizeRaw) ?? .medium }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                // Emit each Section explicitly rather than through a `ForEach` over the groups:
                // on macOS a sidebar `List` whose top-level `ForEach` yields `Section`s drops
                // alternating sections, so the odd groups (Agents & AI, Connectivity) rendered as
                // empty headers. Spelling out the sections sidesteps that; adding a future group is
                // still a one-liner here plus a case in `SettingsGroup`.
                sidebarSection(.interface)
                sidebarSection(.agents)
                sidebarSection(.environments)
                sidebarSection(.connectivity)
                sidebarSection(.hydrangea)
            }
            // Fixed sidebar width: 30% narrower than the main-app sidebar. Equal min/ideal/max sets the
            // SwiftUI hint; the hard pin (non-draggable divider) is enforced in AppKit via
            // `sidebarColumn.fixedWidth`.
            .navigationSplitViewColumnWidth(
                min: sidebarColumn.fixedWidth,
                ideal: sidebarColumn.fixedWidth,
                max: sidebarColumn.fixedWidth)
            // Settings should always show its sidebar: drop the manual collapse control, and pin the
            // AppKit split-view item open so a narrow window can't auto-collapse it either.
            .toolbar(removing: .sidebarToggle)
            // Match the main window's sidebar: a behind-window material, gently washed with the
            // app's sidebar tone, rather than the system's opaque source-list color.
            .background {
                ZStack {
                    WindowGlassBackground()
                    AppTheme.sidebar.opacity(0.55)
                }
                .ignoresSafeArea()
            }
            .background { SidebarColumnConfigurator(controller: sidebarColumn) }
        } detail: {
            // Keep the window compact even for the large infrastructure panes. `Form` does not
            // supply a scroll container of its own on macOS, so put every detail pane in this one
            // shared scroller rather than relying on each tab author to remember to add one.
            // The app's detail surface belongs to this fixed container, never to the scrolling
            // content. That keeps the color stationary while scrolling and lets Settings use the
            // same `DetailSurface` (including Full Glass) as the main window.
            VStack(spacing: 0) {
                ScrollView(.vertical) {
                    detailPane
                        // `Form` is scrollable on macOS too. Hide its system-colored canvas so
                        // it reveals the stationary root detail surface behind it.
                        .scrollContentBackground(.hidden)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollContentBackground(.hidden)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background { DetailSurface().ignoresSafeArea() }
        }
        .navigationSplitViewStyle(.balanced)
        .modifier(WindowToolbarSurface(fullGlass: ultraGlass))
        .background { ToolbarGlassKeeper() }
        .background { WindowTranslucencyConfigurator() }
        // Fixed overall width so the settings window can't be resized narrow (which is what
        // drove the sidebar's auto-collapse). Its height is set from the visible screen in
        // `SettingsWindowConfigurator`, so it never grows beyond the available workspace.
        .frame(minWidth: 840, idealWidth: 840, maxWidth: 840)
        .preferredColorScheme(appearance.colorScheme)
        // Re-key on High Contrast the same way the main window does. This window used to get only
        // the theme, so flipping the toggle recolored the main window while the pane the toggle
        // actually lives in kept the old contrast — the toggle appearing not to take effect.
        .id(HighContrast.sync(highContrast))
        .foregroundStyle(AppTheme.defaultText)
        .dynamicTypeSize(textSize.dynamicTypeSize)
        .background(SettingsWindowConfigurator(reapplyToken: (selection ?? .general).rawValue))
        .onAppear { if selection == nil { selection = SettingsPane(rawValue: storedPane) ?? .general } }
        .onChange(of: selection) { _, pane in if let pane { storedPane = pane.rawValue } }
    }

    /// One titled sidebar section listing its group's panes as selectable rows.
    private func sidebarSection(_ group: SettingsGroup) -> some View {
        Section(group.title) {
            ForEach(group.panes) { pane in
                Label(pane.title, systemImage: pane.symbol)
                    .foregroundStyle(labelColor(for: pane))
                    .tag(pane)
            }
        }
    }

    /// Foreground for one sidebar row. The selected row sits on the system accent's saturated blue
    /// capsule, where the window-wide `AppTheme.defaultText` (a near-black in light mode) barely
    /// separates from it. AppKit would normally invert a selected source-list label to white on its
    /// own, but that root `.foregroundStyle` overrides it — so state it explicitly here.
    ///
    /// Only while the window is emphasized: an unfocused window paints the selection as a pale gray
    /// instead of accent blue, and white on *that* is the same illegibility in reverse.
    private func labelColor(for pane: SettingsPane) -> Color {
        pane == selection && controlActiveState != .inactive ? .white : AppTheme.defaultText
    }

    /// The content column for the current selection. Each case is an existing `Form`-based pane view.
    @ViewBuilder private var detailPane: some View {
        switch selection ?? .general {
        case .general: GeneralSettingsTab()
        case .appearance: AppearanceSettingsTab()
        case .notifications: NotificationSettingsTab()
        case .chats: ChatSettingsTab()
        case .agents: AgentsSettingsTab()
        case .usage: UsageSettingsTab()
        case .intelligence: IntelligenceSettingsTab()
        case .sandbox: SandboxSettingsTab()
        case .virtualMachines: MacVMSettingsTab()
        case .diskSpace: DiskSpaceSettingsTab()
        case .control: ControlSettingsTab()
        case .git: GitSettingsTab()
        case .obsidian: ObsidianSettingsTab()
        case .mcpServers: MCPServersSettingsTab()
        case .hydrangeaStorage: HydrangeaStorageSettingsTab()
        case .hydrangeaNetwork: HydrangeaNetworkSettingsTab()
        case .hydrangeaDevices: HydrangeaDevicesSettingsTab()
        case .hydrangeaDiagnostics: HydrangeaDiagnosticsSettingsTab()
        }
    }
}

/// One selectable pane in the Settings sidebar. Raw values are stable (they back the persisted
/// last-open pane) and need not be contiguous, so panes can be reordered or inserted freely.
private enum SettingsPane: Int, Identifiable, CaseIterable, Hashable {
    case general = 0
    case appearance = 1
    case notifications = 2
    case chats = 3
    case agents = 4
    case intelligence = 5
    case sandbox = 6
    case virtualMachines = 7
    case control = 8
    case git = 9
    /// 10 was the single "Hydrangea" pane before it was split into the four below. It stays with
    /// Storage — the successor that carries the old pane's opening summary — so an install that
    /// last closed Settings there reopens somewhere recognizable.
    case hydrangeaStorage = 10
    case usage = 11
    // 12 was a second pane back when Hydrangea's storage and its mesh were separate tabs. Retired
    // rather than reused: an install that last closed Settings on 12 still has 12 persisted, and
    // handing that number to an unrelated pane would drop those users somewhere arbitrary.
    case hydrangeaNetwork = 13
    case hydrangeaDevices = 14
    case hydrangeaDiagnostics = 15
    case obsidian = 16
    case diskSpace = 17
    case mcpServers = 18

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .general: "General"
        case .appearance: "Appearance"
        case .notifications: "Notifications"
        case .chats: "Chats"
        case .agents: "Agents"
        case .intelligence: "Intelligence"
        case .sandbox: "Sandbox"
        case .virtualMachines: "Virtual Machines"
        case .diskSpace: "Disk Space"
        case .control: "Control"
        case .git: "Git"
        case .obsidian: "Obsidian"
        case .hydrangeaStorage: "Storage"
        case .hydrangeaNetwork: "Network"
        case .hydrangeaDevices: "Devices"
        case .hydrangeaDiagnostics: "Diagnostics"
        case .usage: "Usage"
        case .mcpServers: "MCP Servers"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .appearance: "paintbrush"
        case .notifications: "bell.badge"
        case .chats: "bubble.left.and.bubble.right"
        case .agents: "cpu"
        case .intelligence: "sparkles"
        case .sandbox: "shippingbox"
        case .virtualMachines: "desktopcomputer"
        case .diskSpace: "internaldrive"
        case .control: "lock.shield"
        case .git: "arrow.triangle.branch"
        case .obsidian: "book.closed"
        case .hydrangeaStorage: "circle.dotted.and.circle"
        case .hydrangeaNetwork: "network"
        case .hydrangeaDevices: "laptopcomputer.and.iphone"
        case .hydrangeaDiagnostics: "stethoscope"
        case .usage: "gauge.with.dots.needle.67percent"
        case .mcpServers: "server.rack"
        }
    }
}

/// A titled section in the sidebar. Declaration order here is the on-screen order of both the
/// sections and the panes within them.
private enum SettingsGroup: Int, Identifiable, CaseIterable {
    case interface
    case agents
    case environments
    case connectivity
    case hydrangea

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .interface: "Interface"
        case .agents: "Agents & AI"
        case .environments: "Environments"
        case .connectivity: "Connectivity"
        case .hydrangea: "Hydrangea"
        }
    }

    var panes: [SettingsPane] {
        switch self {
        case .interface: [.general, .appearance, .notifications, .chats]
        case .agents: [.agents, .usage, .intelligence]
        case .environments: [.sandbox, .virtualMachines, .diskSpace]
        case .connectivity: [.git, .obsidian, .mcpServers]
        // Hydrangea is what everything else in Nucleic stands on — one pane per facet (what this
        // Mac keeps, how it reaches your other machines, which machines those are, and how to
        // diagnose it) — and Control, which is who may reach it, sits with them.
        case .hydrangea: [
            .hydrangeaStorage, .hydrangeaNetwork, .hydrangeaDevices, .hydrangeaDiagnostics, .control,
        ]
        }
    }
}

/// Pins the Settings window's chrome that SwiftUI's `Settings` scene otherwise
/// manages on its own: a constant "Nucleic Settings" title (the default would
/// track the selected tab), a vertically resizable frame, and a window level that
/// keeps the panel above the app's other windows while you're using it.
///
/// That level is deliberately *not* pinned to `.floating`. It used to be, so the
/// main window could never cover Settings — but a permanently floating panel
/// decouples looking frontmost from being focused. Click the main window and key
/// status moves there while Settings stays painted on top of it, so ⌘W (and every
/// other keystroke) goes to the window underneath: the panel appears to refuse to
/// close, and the main window silently closes behind it instead. Floating only
/// while Settings is the key window preserves the original intent — nothing covers
/// the panel while it has focus — and guarantees the window on top is always the
/// window receiving the keys.
private struct SettingsWindowConfigurator: NSViewRepresentable {
    /// Re-runs `updateNSView` whenever the selected tab changes so we can restore
    /// the title after the tab switch overwrites it.
    var reapplyToken: Int?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ nsView: NSView, context: Context) {
        // The view has no window on the first pass, and SwiftUI overwrites the title during a tab
        // switch, so re-apply a run-loop turn later — once its own update has settled.
        DispatchQueue.main.async {
            guard let window = nsView.window else { return }
            context.coordinator.adopt(window)
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stopTrackingFocus()
    }

    /// Applies the chrome and keeps the window level in step with focus for as long as the
    /// Settings scene's view tree is alive.
    @MainActor final class Coordinator {
        private weak var window: NSWindow?
        private var focusObservers: [NSObjectProtocol] = []
        private var hasAppliedInitialSize = false

        /// Settings should leave enough of the desktop visible to keep its parent context clear,
        /// while its shared detail scroller exposes every control below the fold.
        private static let maximumWindowHeightRatio: CGFloat = 0.8
        private static let preferredMinimumWindowHeight: CGFloat = 776.16
        private static let fixedWindowWidth: CGFloat = 840

        func adopt(_ window: NSWindow) {
            window.title = "Nucleic Settings"
            window.styleMask.insert(.resizable)
            // SwiftUI reuses one window across close/reopen, so only wire the observers once.
            let isNewWindow = self.window !== window
            if isNewWindow {
                stopTrackingFocus()
                self.window = window
                for name in [
                    NSWindow.didBecomeKeyNotification,
                    NSWindow.didResignKeyNotification,
                    NSWindow.didChangeScreenNotification,
                ] {
                    focusObservers.append(NotificationCenter.default.addObserver(
                        forName: name, object: window, queue: .main
                    ) { [weak self] _ in
                        MainActor.assumeIsolated {
                            self?.applyLevel()
                            self?.applySizeConstraints(centerVertically: false)
                        }
                    })
                }
            }
            applySizeConstraints(centerVertically: isNewWindow || !hasAppliedInitialSize)
            hasAppliedInitialSize = true
            applyLevel()
        }

        /// Float above the app's other windows while Settings holds focus, and sit at the normal
        /// level the moment it doesn't — so stacking order and key status can never disagree.
        private func applyLevel() {
            guard let window else { return }
            let level: NSWindow.Level = window.isKeyWindow ? .floating : .normal
            if window.level != level { window.level = level }
        }

        /// Caps the physical window (not just its content) to 80% of the screen's usable height.
        /// Using `visibleFrame` keeps the panel clear of the menu bar and Dock. When first shown,
        /// center it vertically; later updates preserve a position the user has chosen.
        private func applySizeConstraints(centerVertically: Bool) {
            guard let window, let screen = window.screen ?? NSScreen.main else { return }

            let visibleFrame = screen.visibleFrame
            let maximumHeight = floor(visibleFrame.height * Self.maximumWindowHeightRatio)
            let minimumHeight = min(Self.preferredMinimumWindowHeight, maximumHeight)
            window.minSize = NSSize(width: Self.fixedWindowWidth, height: minimumHeight)
            window.maxSize = NSSize(width: Self.fixedWindowWidth, height: maximumHeight)

            var frame = window.frame
            frame.size.width = Self.fixedWindowWidth
            frame.size.height = min(max(frame.height, minimumHeight), maximumHeight)
            if centerVertically {
                frame.origin.y = visibleFrame.midY - frame.height / 2
            }
            if frame != window.frame {
                window.setFrame(frame, display: true)
            }
        }

        func stopTrackingFocus() {
            focusObservers.forEach(NotificationCenter.default.removeObserver)
            focusObservers.removeAll()
            // Hand the window back at the normal level. A window level is sticky — it stays
            // wherever it was last set until someone sets it back — so tearing down while
            // Settings is key would strand the window floating with no observer left to lower
            // it, and SwiftUI reuses that same window on the next open. The user would see a
            // Settings window that stays on top of everything and can't be sent behind.
            window?.level = .normal
            window = nil
        }
    }
}

/// Appearance: the theme, text size, and color-vision accommodation. Split into its own pane (it
/// used to sit atop the General tab) so the sidebar has a dedicated, discoverable home for how the
/// app looks — the conventional place a mature macOS app keeps these.
private struct AppearanceSettingsTab: View {
    @AppStorage(AppAppearance.storageKey) private var appearanceRaw = AppAppearance.dark.rawValue
    @AppStorage(AppTextSize.storageKey) private var textSizeRaw = AppTextSize.medium.rawValue
    @AppStorage(ColorVisionMode.storageKey) private var colorVisionRaw = ColorVisionMode.standard.rawValue
    @AppStorage(UltraGlass.enabledKey) private var ultraGlass = false
    @AppStorage(HighContrast.enabledKey) private var highContrast = false

    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Theme", selection: $appearanceRaw) {
                    ForEach(AppAppearance.allCases) { Text($0.label).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                Picker("Text size", selection: $textSizeRaw) {
                    ForEach(AppTextSize.allCases) { Text($0.label).tag($0.rawValue) }
                }
                Picker("Color vision", selection: $colorVisionRaw) {
                    ForEach(ColorVisionMode.allCases) { Text($0.label).tag($0.rawValue) }
                }
            }

            Section("Vision") {
                // No `.onChange` hook to keep the rendered contrast in step: both scene roots key
                // their tree on this same stored flag through `HighContrast.sync`, so writing it
                // here is the whole update. The switch and the colors move off one value.
                Toggle("High Contrast", isOn: $highContrast)
                Text("Widens the separation between text, panels, and borders for low vision: "
                     + "pure white or black window backgrounds, near-full-strength label colors, "
                     + "a stronger sidebar highlight, and heavier dividers. Independent of Color "
                     + "vision above — that one remaps hues, this one raises contrast, and both "
                     + "can be on at once.")
                    .font(.caption).foregroundStyle(.secondary)
                if highContrast && ultraGlass {
                    Text("Full Glass is on below. Its translucent surfaces lower contrast by "
                         + "design; turn it off for the strongest result.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("Pair with macOS System Settings → Accessibility → Display for system-wide "
                     + "contrast, reduced transparency, and larger cursors.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Materials") {
                Toggle("Full Glass", isOn: $ultraGlass)
                Text("Full Glass mode replaces most opaque surfaces with the system glass material.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

/// Notifications: how a chat calls you back when it finishes or needs you — completion and blocked
/// sounds, the escalating alarm, and Dock bouncing. Gathered from the old General tab into one pane
/// since they're all facets of the same "get my attention" behavior. Quiet hours sit here too, with
/// their own per-kind selection of which of those alerts they actually silence.
private struct NotificationSettingsTab: View {
    @AppStorage(ChatStatusSounds.playOnDoneKey) private var playDoneSound = true
    @AppStorage(ChatStatusSounds.playOnBlockedKey) private var playBlockedSound = true
    @AppStorage(ChatStatusSounds.escalatingAlarmKey) private var escalatingAlarm = false
    @AppStorage(DockBounce.enabledKey) private var bounceDock = true
    @State private var quietHours: [NotificationDoNotDisturb.TimeRange] = []
    @State private var silencedKinds: Set<NotificationDoNotDisturb.AlertKind> = []

    var body: some View {
        Form {
            Section("Sounds") {
                Toggle("Play a sound when a chat finishes", isOn: $playDoneSound)

                Toggle("Play a sound when a chat needs you", isOn: $playBlockedSound)

                Toggle("Escalating alarm until you return", isOn: $escalatingAlarm)
                    .onChange(of: escalatingAlarm) { _, isOn in
                        if !isOn { ChatAlarm.shared.setActive(false) }  // silence any alarm in progress
                    }
            }

            Section("Do Not Disturb") {
                if quietHours.isEmpty {
                    Text("No quiet hours scheduled.")
                        .foregroundStyle(.secondary)
                }

                ForEach(quietHours.indices, id: \.self) { index in
                    HStack {
                        DatePicker("From", selection: timeBinding($quietHours[index], keyPath: \.startMinutes), displayedComponents: .hourAndMinute)
                        DatePicker("To", selection: timeBinding($quietHours[index], keyPath: \.endMinutes), displayedComponents: .hourAndMinute)
                        Button("Remove", systemImage: "minus.circle") {
                            quietHours.remove(at: index)
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove quiet-hours range")
                    }
                }

                Button("Add time range", systemImage: "plus") {
                    quietHours.append(.init(startMinutes: 22 * 60, endMinutes: 7 * 60))
                }
            }

            Section("Silence During Quiet Hours") {
                ForEach(NotificationDoNotDisturb.AlertKind.allCases) { kind in
                    Toggle(kind.label, isOn: silenceBinding(kind))
                    Text(kind.caption).settingsCaption()
                }

                Text(silencedKinds.isEmpty
                     ? "Nothing is selected, so quiet hours currently silence nothing."
                     : "Anything left off keeps alerting as usual during quiet hours.")
                    .settingsCaption()
            }

            Section("Dock") {
                Toggle("Bounce the Dock icon until you return", isOn: $bounceDock)
                    .onChange(of: bounceDock) { _, isOn in
                        if !isOn { DockBounce.shared.setPending(false) }  // stop any bounce in progress
                    }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            quietHours = NotificationDoNotDisturb.ranges()
            silencedKinds = NotificationDoNotDisturb.silencedKinds()
        }
        .onChange(of: quietHours) { _, ranges in NotificationDoNotDisturb.save(ranges) }
        .onChange(of: silencedKinds) { _, kinds in
            NotificationDoNotDisturb.saveSilencedKinds(kinds)
            // Cut off an alarm already sounding the moment the user opts it into quiet hours,
            // rather than leaving it to ring out the rest of the current pulse.
            if kinds.contains(.escalatingAlarm), NotificationDoNotDisturb.isActive() {
                ChatAlarm.shared.setActive(false)
            }
        }
    }

    /// Per-kind toggle over the one stored selection. The `@State` set is the source of truth;
    /// `.onChange` above persists it, so a flip here is a single write rather than one key per kind.
    private func silenceBinding(
        _ kind: NotificationDoNotDisturb.AlertKind
    ) -> Binding<Bool> {
        Binding(
            get: { silencedKinds.contains(kind) },
            set: { isOn in
                if isOn {
                    silencedKinds.insert(kind)
                } else {
                    silencedKinds.remove(kind)
                }
            })
    }

    private func timeBinding(
        _ range: Binding<NotificationDoNotDisturb.TimeRange>,
        keyPath: WritableKeyPath<NotificationDoNotDisturb.TimeRange, Int>
    ) -> Binding<Date> {
        Binding(
            get: {
                let calendar = Calendar.current
                var components = calendar.dateComponents([.year, .month, .day], from: .now)
                components.hour = range.wrappedValue[keyPath: keyPath] / 60
                components.minute = range.wrappedValue[keyPath: keyPath] % 60
                return calendar.date(from: components) ?? .now
            },
            set: { date in
                let components = Calendar.current.dateComponents([.hour, .minute], from: date)
                range.wrappedValue[keyPath: keyPath] = (components.hour ?? 0) * 60 + (components.minute ?? 0)
            })
    }
}

/// General: app-wide behavior that doesn't belong to a more specific pane — the home streak, power
/// (sleep) management, to-do labeling, diagnostics, privacy, updates, and the version footer.
/// Appearance and notification behaviors now have their own panes, leaving this one focused.
private struct GeneralSettingsTab: View {
    @AppStorage(StreakBadge.showKey) private var showStreak = true
    @AppStorage(SleepBlocker.enabledKey) private var blockSleep = false
    @State private var sleepBlocker = SleepBlocker.shared
    @AppStorage(BackgroundService.enabledKey) private var runInBackground = true
    @State private var loginAgent = BackgroundLoginAgent.shared
    @AppStorage(TriageLabelStyle.encouragingKey) private var encouragingTriageLabels = true
    @AppStorage(SingularityPreparation.enabledKey) private var singularityPreparation = false
    @AppStorage(MoveDiagnostics.loggingEnabledKey) private var smartMoveLogging = false
    @AppStorage(HeartbeatSettings.shareAnonymousUsageKey) private var shareAnonymousUsage = true
    /// Auto-update controller (shared with the sidebar banner). Drives the "Updates" section's
    /// manual check; its background updates surface in the sidebar, not here.
    @EnvironmentObject private var updater: AppUpdater

    var body: some View {
        Form {
            Section("Home") {
                Toggle("Show streak counter", isOn: $showStreak)
            }

            Section("Power") {
                Toggle("Smart Sleep", isOn: Binding(
                    get: { blockSleep },
                    set: { isOn in
                        blockSleep = isOn
                        sleepBlocker.setEnabled(isOn)
                    }))
                Text("Blocks sleep while agents are running, uses DarkWake when no agents are "
                     + "running to preserve power while staying up-to-date.")
                    .settingsCaption()
                if blockSleep, sleepBlocker.requiresHelperApproval {
                    Button("Approve Smart Sleep Helper…") {
                        sleepBlocker.openHelperApprovalSettings()
                    }
                    Text("In System Settings, go to General > Login Items & Extensions, then turn "
                         + "on Nucleic under Allow in the Background.")
                        .settingsCaption()
                }
                if blockSleep, let error = sleepBlocker.lastError {
                    Text(error)
                        .settingsCaption()
                        .foregroundStyle(.red)
                }
            }

            Section("Background") {
                Toggle("Keep running in the menu bar", isOn: $runInBackground)
                Text("When the last window closes, Nucleic stays in the menu bar so this Mac "
                     + "stays on the Hydrangea mesh: paired devices can reach it, and its "
                     + "projects keep syncing. Quitting takes it offline.")
                    .settingsCaption()
                Toggle("Start at login", isOn: Binding(
                    get: { loginAgent.isOn },
                    set: { isOn in Task { await loginAgent.setEnabled(isOn) } }))
                    .disabled(loginAgent.state == .unavailable)
                Text("Starts Nucleic in the menu bar, with no window, when you log in, and "
                     + "restarts it if it crashes.")
                    .settingsCaption()
                switch loginAgent.state {
                case .requiresApproval:
                    Button("Allow in Login Items…") { loginAgent.openApprovalSettings() }
                    Text("In System Settings, go to General > Login Items & Extensions, then turn "
                         + "on Nucleic under Allow in the Background.")
                        .settingsCaption()
                case .unavailable:
                    Text("Available in packaged builds only.").settingsCaption()
                case .failed(let error):
                    Text(error).settingsCaption().foregroundStyle(.red)
                case .notRegistered, .enabled:
                    EmptyView()
                }
            }
            .task { await loginAgent.refresh() }
            .onChange(of: runInBackground) { _, isOn in
                // Without the menu-bar item an accessory process has no way back in; restore the
                // Dock icon so the app stays reachable.
                if !isOn { NSApp.setActivationPolicy(.regular) }
            }

            Section("To-dos") {
                Toggle("Encouraging to-do labels", isOn: $encouragingTriageLabels)
            }

            Section("Diagnostics") {
                Toggle("Smart Move logging", isOn: $smartMoveLogging)
                Button("Reveal Log in Finder") {
                    let url = MoveDiagnostics.logFileURL
                    if FileManager.default.fileExists(atPath: url.path) {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    } else {
                        try? FileManager.default.createDirectory(
                            at: MoveDiagnostics.supportDirectory, withIntermediateDirectories: true)
                        NSWorkspace.shared.activateFileViewerSelecting([MoveDiagnostics.supportDirectory])
                    }
                }
                .controlSize(.small)
            }

            Section("Privacy") {
                Toggle("Share anonymous usage", isOn: $shareAnonymousUsage)
            }

            Section("Singularity preparation") {
                Toggle("Prepare for the singularity", isOn: $singularityPreparation)
            }

            // Manual update check. Background updates surface as an unobtrusive sidebar banner;
            // this is the on-demand check. Shown only for builds wired for auto-update (a packaged
            // canary/beta/rc/stable embeds an appcast feed — dev/local builds keep the updater dormant).
            if updater.isConfigured {
                Section("Updates") {
                    HStack(spacing: 8) {
                        // Whenever an update is known to be available — whether this tab's manual
                        // check found it or a background check surfaced it in the sidebar banner —
                        // the button flips in place to "Update Now" rather than graying out. That
                        // keeps the action in the spot users know, instead of forcing them over to
                        // the sidebar banner they may not notice.
                        if let version = updater.availableUpdateVersion {
                            Button("Update Now — version \(version)") { updater.installUpdateFromSettings() }
                                .controlSize(.small)
                        } else {
                            Button("Check for Updates…") { updater.checkForUpdates() }
                                .controlSize(.small)
                                .disabled(!updater.canCheckForUpdates)
                        }
                        updateStatusLabel
                        Spacer()
                    }
                }
            }

            // App identity footer: the running version and the build (git commit) it was
            // compiled from. Sits below the Updates section's "Check for Updates…" button and
            // stays visible even on dev/local builds, where that section is hidden — so the
            // exact build can be read (and copied for a bug report) without leaving Settings.
            HStack {
                Spacer()
                Text(Self.versionFooter)
                    .settingsCaption()
                    .textSelection(.enabled)
                Spacer()
            }
            .listRowBackground(Color.clear)
        }
        .formStyle(.grouped)
    }

    /// "Version 0.1.0 (build a1b2c3d 863)" — the marketing version (`CFBundleShortVersionString`),
    /// the commit the binary was built from, and the monotonic `CFBundleVersion` build number,
    /// all resolved once by `BuildInfo`.
    private static var versionFooter: String {
        let info = BuildInfo.current
        let build = [info.buildLabel, info.buildNumber].compactMap { $0 }.joined(separator: " ")
        return "Version \(info.version ?? "—") (build \(build))"
    }

    /// The text/spinner shown next to the update button, reflecting the last manual check.
    @ViewBuilder private var updateStatusLabel: some View {
        switch updater.manual {
        case .checking:
            ProgressView().controlSize(.small)
        case .upToDate:
            Text("You're up to date").settingsCaption()
        case .downloading(let fraction):
            Text(fraction > 0 ? "Updating… \(Int((fraction * 100).rounded()))%" : "Updating…")
                .settingsCaption()
        case .error(let message):
            Text(message).settingsCaption()
        case .idle, .found:
            EmptyView()
        }
    }
}

/// Sandbox containers: the app-wide container service and per-session sandbox containers (for
/// non-control projects). Nucleic Control settings live in their own tab.
private struct SandboxSettingsTab: View {
    @Environment(AppStore.self) private var store

    @AppStorage(ContainerServiceSettings.sandboxByDefaultKey) private var sandboxByDefault = false
    @AppStorage(ContainerServiceSettings.hostExecEnabledKey) private var hostExecEnabled = true
    @AppStorage(ContainerServiceSettings.sessionContainerCPUsKey)
    private var sessionCPUs = ContainerServiceSettings.defaultContainerCPUs
    @AppStorage(ContainerServiceSettings.sessionContainerMemoryGiBKey)
    private var sessionMemoryGiB = ContainerServiceSettings.defaultContainerMemoryGiB
    @AppStorage(ContainerCloneRetentionPolicy.storageKey)
    private var cloneRetentionRaw = ContainerCloneRetentionPolicy.fallback.rawValue
    @AppStorage(ScratchContainerRetentionPolicy.storageKey)
    private var scratchRetentionRaw = ScratchContainerRetentionPolicy.fallback.rawValue

    private var cloneRetentionPolicy: ContainerCloneRetentionPolicy {
        ContainerCloneRetentionPolicy(rawValue: cloneRetentionRaw) ?? .fallback
    }
    private var scratchRetentionPolicy: ScratchContainerRetentionPolicy {
        ScratchContainerRetentionPolicy(rawValue: scratchRetentionRaw) ?? .fallback
    }

    /// A specific reason the in-process container runtime is unavailable on this machine, or `nil`
    /// when supported. `nil` until checked on first appearance; drives the "unsupported" hint.
    @State private var unsupportedReason: String?

    var body: some View {
        Form {
            Section("Sandbox containers") {
                // The container service has no off switch: Nucleic Control runs every project
                // through it, and the sandbox image is fetched automatically on first launch.
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                    Text("The container service is always on — Nucleic Control runs every "
                         + "project's sessions in Nucleic's managed sandbox.")
                        .font(.caption)
                }
                LearnMoreLink("How agent sandboxing works", url: SupportURL.sandboxes)

                if let unsupportedReason {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("Container sandboxing isn't available. \(unsupportedReason)")
                            .font(.caption)
                    }
                }
            }
            .task { unsupportedReason = ContainerEngine.unsupportedReason }

            Section("Disk") {
                Picker("Delete idle chat sandboxes", selection: $cloneRetentionRaw) {
                    ForEach(ContainerCloneRetentionPolicy.allCases) { Text($0.label).tag($0.rawValue) }
                }
                Text(cloneRetentionPolicy == .never
                    ? "Idle chat sandboxes are kept on disk indefinitely. They're still removed "
                        + "when the chat is archived or deleted."
                    : "A chat whose sandbox has sat unused for \(cloneRetentionPolicy.durationPhrase) "
                        + "has its container filesystem deleted \u{2014} several gigabytes each. "
                        + "Nothing about the chat is lost: the next turn rebuilds the sandbox from "
                        + "the image. A chat that's mid-turn or open on screen is never touched.")
                    .settingsCaption()

                Picker("Delete idle agent scratch boxes", selection: $scratchRetentionRaw) {
                    ForEach(ScratchContainerRetentionPolicy.allCases) { Text($0.label).tag($0.rawValue) }
                }
                Text(scratchRetentionPolicy == .never
                    ? "Scratch boxes are kept for as long as their chat is, and removed with it."
                    : "The throwaway containers agents create for builds and tests are deleted "
                        + "after \(scratchRetentionPolicy.durationPhrase) idle. A task that spins up "
                        + "several of these is usually where the disk goes; the agent recreates one "
                        + "in seconds. Boxes running a background wait are left alone.")
                    .settingsCaption()
            }

            Section("New projects") {
                Toggle("Sandbox new projects by default", isOn: $sandboxByDefault)
            }

            Section("Host access") {
                Toggle(isOn: $hostExecEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Allow the host_exec tool")
                        Text("Lets sandboxed agents request to run commands on the host machine "
                             + "(outside the container) — e.g. building or running a macOS binary. "
                             + "Chats in Auto run these commands without asking; every other chat "
                             + "needs your explicit approval for each one. Turn this off to remove "
                             + "the escape hatch entirely: the tool is never offered and the agent is "
                             + "never told it exists, regardless of a project's \"Allow host build/run\" "
                             + "setting."
                             + HostWriteTexts.hostExecSettingsCopyNote)
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            // Per-session sandbox resource controls aren't wired up yet; show them disabled and
            // grayed out so the capability is visible but clearly not yet available.
            Section("Per-Session sandbox (coming soon)") {
                Stepper("CPUs: \(sessionCPUs)", value: $sessionCPUs, in: 1...32)
                Stepper("Memory: \(sessionMemoryGiB) GB", value: $sessionMemoryGiB, in: 1...128)
            }
            .disabled(true)
            .opacity(0.5)
        }
        .formStyle(.grouped)
        .onAppear { pushDefaults() }
        .onChange(of: cloneRetentionRaw) { _, _ in pushDefaults() }
        .onChange(of: scratchRetentionRaw) { _, _ in pushDefaults() }
    }

    private func pushDefaults() {
        store.containerCloneRetentionInterval = cloneRetentionPolicy.interval
        store.scratchContainerRetentionInterval = scratchRetentionPolicy.interval
    }
}

/// The Virtual Machines tab: the macOS-guest VM service (Apple `Virtualization`). Enables the
/// `mac_vm_exec` tool — each agent session gets its own isolated macOS VM for Xcode/simulator work,
/// the per-agent alternative to the shared-host `host_exec` (see docs/MACOS_VM.md). Also drives the
/// one-time golden base-image build and shows the live VMs.
private struct MacVMSettingsTab: View {
    @Environment(AppStore.self) private var store
    @AppStorage(MacVMSettings.serviceEnabledKey) private var serviceEnabled = false
    @AppStorage(MacVMSettings.exposeByDefaultKey) private var exposeByDefault = true
    @AppStorage(MacVMSettings.computerUseByDefaultKey) private var computerUseByDefault = true
    @AppStorage(MacVMSettings.axAgentEnabledKey) private var axAgentEnabled = false
    @AppStorage(MacVMSettings.autoOpenVMMonitorsKey) private var autoOpenVMMonitors = false
    @AppStorage(MacVMSettings.pictureInPictureVMMonitorsKey) private var pipVMMonitors = true
    @AppStorage(MacVMSettings.vmCPUsKey) private var vmCPUs = MacVMSettings.defaultVMCPUs
    @AppStorage(MacVMSettings.vmMemoryGiBKey) private var vmMemoryGiB = MacVMSettings.defaultVMMemoryGiB
    @AppStorage(MacVMSettings.maxConcurrentVMsKey)
    private var maxConcurrent = MacVMSettings.defaultMaxConcurrentVMs
    @AppStorage(MacVMSettings.maxConcurrentTotalVMsKey)
    private var maxConcurrentTotal = MacVMSettings.defaultMaxConcurrentTotalVMs

    // Linux VM service (a separate, independently-gated guest OS on the same Virtualization stack).
    @AppStorage(MacVMSettings.linuxServiceEnabledKey) private var linuxServiceEnabled = false
    @AppStorage(MacVMSettings.linuxExposeByDefaultKey) private var linuxExposeByDefault = true
    @AppStorage(MacVMSettings.linuxComputerUseByDefaultKey) private var linuxComputerUseByDefault = true
    @AppStorage(MacVMSettings.linuxAxAgentEnabledKey) private var linuxAxAgentEnabled = false

    // Cross-guest computer-use default + the agent-container tool gate (a container-service setting,
    // surfaced here alongside the VM controls so all virtualization knobs live together).
    @AppStorage(MacVMSettings.defaultComputerUseVMTypeKey)
    private var defaultComputerUseVMType = ComputerUseVMType.linux.rawValue
    @AppStorage(ContainerServiceSettings.agentContainersEnabledKey)
    private var agentContainersEnabled = true

    @State private var baseProgress: MacVMBaseProgress?
    /// Ordered list of build phases observed so far in the current build, so completed steps stay
    /// on screen as a checklist and the whole thing visibly advances (rather than one lone spinner
    /// that reads as "frozen" during a long indeterminate phase). Reset whenever no build is running.
    @State private var seenBuildPhases: [MacVMBaseProgress.Phase] = []
    @State private var runningVMs: [MacVMEntry] = []
    @State private var baseOSVersion: String?
    @State private var baseStatus: MacVMBaseStatus?
    @State private var buildError: String?
    @State private var building = false
    @State private var deleting = false
    // Linux base build/state (the build-progress bar `baseProgress` is shared — only one base builds
    // at a time — and routed to whichever section started it via `linuxBuilding`).
    @State private var linuxBaseStatus: MacVMBaseStatus?
    @State private var linuxBuildError: String?
    @State private var linuxBuilding = false
    @State private var linuxDeleting = false
    @State private var confirmingLinuxDelete = false
    /// Drives the "Delete base image" destructive confirmation dialog.
    @State private var confirmingBaseDelete = false
    /// Whether the base-build diagnostic monitor window is currently shown.
    @State private var observingBaseVM = false
    /// Whether the (design-only) Linux "Packages…" panel is presented.
    @State private var showingPackages = false
    /// Host paths of the user-picked `.app` bundles to bake into the base image's `/Applications`
    /// (Settings → "Included apps"). Loaded from / written back to `MacVMSettings.bundledAppPaths`.
    @State private var bundledApps: [String] = []
    /// Whether an app bundle is currently being dragged over the "Included apps" drop zone.
    @State private var appDropTargeted = false
    /// True while a "Copy to running VMs" push is in flight (disables the button).
    @State private var pushingApps = false
    /// The outcome of the last "Copy to running VMs" push, shown beneath the button.
    @State private var appPushStatus: String?
    /// True while an "Add to base image" injection (boot base → copy → power off) is in flight.
    @State private var addingToBase = false
    /// The outcome of the last "Add to base image" injection, shown beneath the button.
    @State private var baseAddStatus: String?
    /// Ids of the common packages (``MacVMPackage``) opted into installing in the base image (Settings →
    /// "Common packages"). Loaded from / written back to `MacVMSettings.selectedPackageIDs`.
    @State private var selectedPackageIDs: Set<String> = []
    /// True while a "Copy to running VMs" package push is in flight (disables the button).
    @State private var pushingPackages = false
    /// The outcome of the last package "Copy to running VMs" push, shown beneath the button.
    @State private var packagePushStatus: String?
    /// True while an "Add to base image" package injection is in flight.
    @State private var addingPackagesToBase = false
    /// The outcome of the last package "Add to base image" injection, shown beneath the button.
    @State private var packageAddStatus: String?

    private var supported: Bool { store.macVMSupported }

    /// True when every configured "Included app" has already been staged into the installed base image
    /// — either by a prior Import or automatically during base provisioning (both record the app's path
    /// in ``MacVMBaseStatus/installedAppPaths``). With nothing left to import, the Import button greys
    /// out. `false` when there are no configured apps (there's simply nothing to import).
    private var allIncludedAppsImported: Bool {
        guard let baseStatus, !bundledApps.isEmpty else { return false }
        let imported = Set(baseStatus.installedAppPaths)
        return bundledApps.allSatisfy { imported.contains($0) }
    }

    /// True while at least one of the two guest services is enabled — the gate for the shared
    /// session-default and resource controls, which are meaningless with no VM to run.
    private var anyServiceEnabled: Bool { serviceEnabled || linuxServiceEnabled }

    /// Single pane covering both guest OSes (macOS, Linux) and the knobs shared by both. The top of
    /// the pane holds the cross-guest switches — which engines are on, how the agent may drive them,
    /// and session defaults — so the per-platform sections below can focus purely on base images and
    /// the apps/packages baked into them.
    var body: some View {
        Form {
            virtualizationEngineSection
            computerUseSection
            macOSSection
            linuxSection
            resourcesSection
            runningNowSection
        }
        .formStyle(.grouped)
        .task { await poll() }
        .onReceive(NotificationCenter.default.publisher(for: .macVMObserverWindowClosed)) { note in
            // The user closed the base-build diagnostic monitor window directly (red X) instead of via
            // "Hide VM screen" — flip the toggle back to "Show" and clear the engine's remembered
            // request so it doesn't pop back. (Ignore closes of any other surface's viewer.)
            guard note.object as? String == MacVMEngine.baseProvisionSurfaceName, observingBaseVM
            else { return }
            observingBaseVM = false
            Task { await store.setMacVMBaseObserver(visible: false) }
        }
        .onAppear {
            reconcileBaseImageChoice()
            bundledApps = MacVMSettings.bundledAppPaths
            selectedPackageIDs = Set(MacVMSettings.selectedPackageIDs)
            // Exposing a session's own VMs is now always-on — normalize any stored opt-out.
            exposeByDefault = true
            linuxExposeByDefault = true
        }
        .sheet(isPresented: $showingPackages) { LinuxPackagesSheet() }
    }

    // MARK: - Virtualization engine (which guests are available)

    @ViewBuilder private var virtualizationEngineSection: some View {
        Section("Virtualization engine") {
            Toggle("macOS", isOn: $serviceEnabled)
                .disabled(!supported)
            Toggle("Linux", isOn: $linuxServiceEnabled)
                .disabled(!supported)
            if !supported {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text("Virtual machines require an Apple silicon Mac.").font(.caption)
                }
            } else {
                LearnMoreLink(url: SupportURL.virtualMachines)
            }
        }
    }

    // MARK: - Shared session defaults

    /// True when both guests are set to allow kernel-level use — the "on" state of the merged
    /// "Kernel-level use" toggle, and the gate for whether "Semantic understanding" is shown.
    private var kernelUseBoth: Bool { computerUseByDefault && linuxComputerUseByDefault }

    /// Binding for the merged "Kernel-level use" toggle. Writes both guests together; turning it off
    /// also clears both guests' semantic flag, which builds on kernel-level use.
    private var kernelUseBothBinding: Binding<Bool> {
        Binding(
            get: { kernelUseBoth },
            set: {
                computerUseByDefault = $0
                linuxComputerUseByDefault = $0
                if !$0 { axAgentEnabled = false; linuxAxAgentEnabled = false }
            })
    }

    /// Binding for the merged "Semantic understanding" toggle (both guests written together).
    private var semanticBothBinding: Binding<Bool> {
        Binding(
            get: { axAgentEnabled && linuxAxAgentEnabled },
            set: { axAgentEnabled = $0; linuxAxAgentEnabled = $0 })
    }

    // MARK: - macOS (base image + included apps)

    @ViewBuilder private var macOSSection: some View {
        Section("macOS virtual machines") {
            if let baseOSVersion {
                LabeledContent("Base image", value: "macOS \(baseOSVersion)")
            }
            if building, baseProgress == nil, !linuxBuilding {
                // `building` flips true synchronously on click, but the engine's first progress
                // phase can be up to ~a minute out — it loads/validates the cached (~14 GB) restore
                // image, or stages the provisioning share and boots the guest, before publishing a
                // phase. Without this the panel just shows the greyed-out "…" menu and the action
                // feels dead; a spinner bridges the gap until the real phase checklist takes over.
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Starting base image build…").settingsCaption()
                }
            } else if let baseProgress, building, !linuxBuilding {
                // Gated on `building` (the engine's own in-flight flag), not just on progress being
                // non-nil: a finished build leaves a terminal `.ready` progress behind, and keying the
                // checklist off that alone pinned the panel to "Base macOS image ready" forever —
                // hiding the settled row's "…" menu, so the base couldn't be rebuilt or deleted until
                // the app relaunched. The engine now clears the terminal phase too (belt and braces).
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(seenBuildPhases, id: \.self) { phase in
                        buildStageRow(
                            phase, os: .macOS,
                            active: phase == baseProgress.phase && phase != .ready,
                            fraction: baseProgress.fraction,
                            detail: phase == baseProgress.phase ? baseProgress.detail : nil)
                    }
                }
                Text("This can take a while — installing and provisioning macOS downloads several "
                    + "gigabytes and reboots the guest a few times. You can leave this and keep working; "
                    + "it runs in the background.")
                    .settingsCaption()
                // Once the build reaches `.ready` the provisioning VM has already powered off and its
                // surface detached (there's no live screen left to show), so drop the toggle entirely.
                if baseProgress.phase != .ready {
                    Button {
                        Task {
                            observingBaseVM.toggle()
                            await store.setMacVMBaseObserver(visible: observingBaseVM)
                        }
                    } label: {
                        Label(
                            observingBaseVM ? "Hide VM screen" : "Show VM screen",
                            systemImage: observingBaseVM ? "eye.slash" : "eye")
                    }
                }
            } else if let baseStatus, baseStatus.installed {
                // Built: the status line reads as "Ready — …", with the destructive/rebuild actions
                // tucked into a trailing "…" menu so the settled state stays uncluttered.
                HStack {
                    baseStatusView(baseStatus)
                    Spacer()
                    Menu {
                        Button {
                            Task { await runBaseBuild() }
                        } label: {
                            Label("Rebuild / re-provision base image", systemImage: "arrow.clockwise")
                        }
                        .disabled(building || deleting)
                        // The MDM pass alone, against the existing install: minutes instead of the ~40
                        // a rebuild costs, over the identical Mode A path. Without this the only way to
                        // exercise enrollment was a full rebuild, which is why the fast loop the repair
                        // was designed around went unused.
                        Button {
                            Task { await runMDMRevalidation() }
                        } label: {
                            Label("Re-run MDM enrollment pass", systemImage: "checkmark.shield")
                        }
                        .disabled(building || deleting)
                        Divider()
                        // Deliberately NOT disabled while a build is in flight: a wedged pass is exactly
                        // when these are needed, and gating them on `building` is what left a stuck
                        // provisioning run with no way out but quitting the app.
                        Button {
                            Task { await forceCancelBaseWork() }
                        } label: {
                            Label("Force cancel provisioning", systemImage: "stop.circle")
                        }
                        Button(role: .destructive) {
                            confirmingBaseDelete = true
                        } label: {
                            Label("Force delete base image…", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(!supported)
                }
                // The persisted reason, not `buildError`: that dies with this tab and is never set by a
                // launch-time re-provision, which left only "rebuild" with no why. Suppressed when this
                // tab's own error is showing below, which says the same thing.
                if !baseStatus.provisioned, buildError == nil,
                    let failure = baseStatus.lastProvisionFailure
                {
                    Text("Last provisioning attempt failed: \(failure)")
                        .font(.caption).foregroundStyle(.red)
                        .lineLimit(12)
                        .textSelection(.enabled)
                }
            } else {
                Button {
                    Task { await runBaseBuild() }
                } label: {
                    Label("Build base image", systemImage: "square.and.arrow.down.on.square")
                        .padding(.vertical, 4)
                }
                .disabled(!supported || building || deleting)
                LearnMoreLink("How base-image builds work", url: SupportURL.macVMBaseImage)
            }
            if let buildError {
                Text(buildError).font(.caption).foregroundStyle(.red)
            }
            Text("The base installs the latest macOS release this Mac supports.")
                .font(.caption).foregroundStyle(.secondary)

            includedAppsControls

            commonPackagesControls

        }
        .disabled(!serviceEnabled || !supported)
        .confirmationDialog(
            "Force delete the installed base image?", isPresented: $confirmingBaseDelete,
            titleVisibility: .visible
        ) {
            Button("Delete & reinstall (keep download)", role: .destructive) {
                Task { await deleteBaseImage(includingRestoreImages: false) }
            }
            Button("Delete & re-download everything", role: .destructive) {
                Task { await deleteBaseImage(includingRestoreImages: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Cancels any provisioning pass in flight, powers off its guest, and removes the "
                + "installed macOS base so the next build reinstalls from scratch — unlike Rebuild, "
                + "which only re-provisions the existing install. This does not wait for a stuck pass "
                + "to finish or ask it politely. Keep the cached ~14 GB restore image for a faster "
                + "reinstall, or re-download it too for a fully clean slate. Running sessions and any "
                + "configured prebuilt base are unaffected.")
        }
    }

    /// The "Included apps" controls — a drop zone plus the import/copy actions — merged inline into
    /// the macOS section. Dropped `.app` bundles are baked into the base image.
    @ViewBuilder private var includedAppsControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !bundledApps.isEmpty {
                ForEach(bundledApps, id: \.self) { path in
                    includedAppRow(path)
                }
            }

            HStack {
                Button {
                    chooseApps()
                } label: {
                    Label("Add app…", systemImage: "plus")
                }
                if let baseStatus, baseStatus.installed {
                    Button {
                        Task { await addAppsToBase() }
                    } label: {
                        Label(
                            addingToBase ? "Importing…" : "Import",
                            systemImage: "square.and.arrow.down.on.square")
                    }
                    .disabled(
                        addingToBase || building || deleting || bundledApps.isEmpty
                            || allIncludedAppsImported)
                }
                if !bundledApps.isEmpty {
                    Spacer()
                    Text("^[\(bundledApps.count) app](inflect: true)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(
                    appDropTargeted ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear),
                    style: StrokeStyle(lineWidth: 2, dash: [5]))
        )
        .dropDestination(for: URL.self) { urls, _ in
            addApps(urls)
        } isTargeted: { appDropTargeted = $0 }

        if let baseAddStatus {
            Text(baseAddStatus).font(.caption).foregroundStyle(.secondary)
        }

        if !runningVMs.isEmpty {
            Button {
                Task { await pushAppsToRunningVMs() }
            } label: {
                HStack(spacing: 6) {
                    if pushingApps { ProgressView().controlSize(.small) }
                    Label(
                        "Copy to \(runningVMs.count) running VM\(runningVMs.count == 1 ? "" : "s")",
                        systemImage: "arrow.down.app")
                }
            }
            .disabled(pushingApps || bundledApps.isEmpty)
            if let appPushStatus {
                Text(appPushStatus).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// The "Common packages" controls — a checklist of curated tools the guest fetches and installs
    /// itself (e.g. the latest Chrome), plus the same import/copy actions as "Included apps". Entries
    /// the platform can't automate yet (``MacVMPackage/available`` == false) show grayed out with a
    /// note, so the UI advertises what's coming without letting it be selected.
    /// Whether the catalog holds anything the operator can actually select and install. False while
    /// every entry is an unavailable placeholder, which is the state today (Chrome moved out of the
    /// catalog — every base installs Chrome for Testing unconditionally — leaving only the Xcode row).
    static var hasInstallablePackages: Bool {
        MacVMPackage.catalog.contains(where: \.isInstallable)
    }

    @ViewBuilder private var commonPackagesControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Common packages")
                .font(.callout.weight(.medium))
            Text("Tools the VM downloads and installs itself — no bundle to supply.")
                .font(.caption).foregroundStyle(.secondary)

            ForEach(MacVMPackage.catalog) { pkg in
                commonPackageRow(pkg)
            }

            // Every entry is a "coming soon" placeholder today, so there is nothing to install and the
            // actions below would render permanently disabled — hide them rather than show dead controls.
            if Self.hasInstallablePackages {
                HStack {
                    if let baseStatus, baseStatus.installed {
                        Button {
                            Task { await addPackagesToBase() }
                        } label: {
                            Label(
                                addingPackagesToBase ? "Importing…" : "Import",
                                systemImage: "square.and.arrow.down.on.square")
                        }
                        .disabled(
                            addingPackagesToBase || building || deleting || selectedPackageIDs.isEmpty)
                    }
                    if !selectedPackageIDs.isEmpty {
                        Spacer()
                        Text("^[\(selectedPackageIDs.count) package](inflect: true) selected")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)

        if let packageAddStatus {
            Text(packageAddStatus).font(.caption).foregroundStyle(.secondary)
        }

        if Self.hasInstallablePackages, !runningVMs.isEmpty {
            Button {
                Task { await pushPackagesToRunningVMs() }
            } label: {
                HStack(spacing: 6) {
                    if pushingPackages { ProgressView().controlSize(.small) }
                    Label(
                        "Install in \(runningVMs.count) running VM\(runningVMs.count == 1 ? "" : "s")",
                        systemImage: "arrow.down.app")
                }
            }
            .disabled(pushingPackages || selectedPackageIDs.isEmpty)
            if let packagePushStatus {
                Text(packagePushStatus).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// One row in the "Common packages" checklist: a toggle bound to the selection for installable
    /// packages, or a disabled row with the "coming soon" note for placeholders.
    @ViewBuilder private func commonPackageRow(_ pkg: MacVMPackage) -> some View {
        Toggle(isOn: Binding(
            get: { selectedPackageIDs.contains(pkg.id) },
            set: { on in
                if on { selectedPackageIDs.insert(pkg.id) } else { selectedPackageIDs.remove(pkg.id) }
                MacVMSettings.setSelectedPackageIDs(MacVMPackage.catalog.map(\.id)
                    .filter { selectedPackageIDs.contains($0) })
            })
        ) {
            VStack(alignment: .leading, spacing: 1) {
                Text(pkg.name).font(.callout)
                let subtext = pkg.available ? pkg.summary : (pkg.unavailableNote ?? pkg.summary)
                if !subtext.isEmpty {
                    Text(subtext)
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .toggleStyle(.checkbox)
        .disabled(!pkg.isInstallable)
    }

    // MARK: - Linux guest sections

    @ViewBuilder private var linuxSection: some View {
        Section("Linux virtual machines") {
            if let s = linuxBaseStatus, s.installed {
                LabeledContent("Base image") {
                    HStack(spacing: 3) {
                        Text(linuxDistroLabel(s))
                        // The arrow reads as "there's more to this name" — hydrangeaOS gets its own page.
                        Link(destination: URL(
                            string: "https://nucleic.blakeslee.xyz/technologies.html")!) {
                            Image(systemName: "arrow.up.right").imageScale(.small)
                        }
                    }
                }
            }
            if let baseProgress, linuxBuilding {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(seenBuildPhases, id: \.self) { phase in
                        buildStageRow(
                            phase, os: .linux,
                            active: phase == baseProgress.phase && phase != .ready,
                            fraction: baseProgress.fraction,
                            detail: phase == baseProgress.phase ? baseProgress.detail : nil)
                    }
                }
                Text("This can take a while — downloading and assembling the hydrangeaOS base, then "
                    + "installing the desktop and toolchain. It runs in the background; you can keep "
                    + "working.")
                    .settingsCaption()
            } else if let s = linuxBaseStatus, s.installed {
                HStack {
                    linuxBaseStatusView(s)
                    Spacer()
                    Menu {
                        Button {
                            Task { await runLinuxBaseBuild() }
                        } label: {
                            Label("Rebuild Linux base image", systemImage: "arrow.clockwise")
                        }
                        Button(role: .destructive) {
                            confirmingLinuxDelete = true
                        } label: {
                            Label("Delete Linux base image…", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(!supported || linuxBuilding || linuxDeleting)
                }
            } else {
                Button {
                    Task { await runLinuxBaseBuild() }
                } label: {
                    Label("Build Linux base image", systemImage: "square.and.arrow.down.on.square")
                        .padding(.vertical, 4)
                }
                .disabled(!linuxServiceEnabled || !supported || linuxBuilding || linuxDeleting || building)
            }
            if let linuxBuildError {
                Text(linuxBuildError).font(.caption).foregroundStyle(.red)
            }

            Button {
                showingPackages = true
            } label: {
                Label("Packages…", systemImage: "shippingbox")
            }
        }
        .disabled(!linuxServiceEnabled || !supported)
        .confirmationDialog(
            "Delete the installed Linux base image?", isPresented: $confirmingLinuxDelete,
            titleVisibility: .visible
        ) {
            Button("Delete & rebuild", role: .destructive) {
                Task { await deleteLinuxBaseImage() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes the installed Linux base so the next build rebuilds it from scratch. "
                + "Running sessions are unaffected.")
        }
    }

    /// The Linux base "Ready — …" status line (or an "incomplete, rebuild" note), mirroring
    /// ``baseStatusView`` for macOS.
    @ViewBuilder private func linuxBaseStatusView(_ status: MacVMBaseStatus) -> some View {
        if status.provisioned {
            Label("Ready — hydrangeaOS desktop guest (GNOME 50 + computer use).", systemImage: "checkmark.seal.fill")
                .font(.caption).foregroundStyle(.green)
        } else {
            Label("Installed — firstboot provisioning incomplete; rebuild.",
                systemImage: "checkmark.circle").font(.caption)
        }
    }

    /// A friendly distro label for the installed Linux base (e.g. "hydrangeaOS 26.07"), the Linux
    /// counterpart to the macOS "Installed guest macOS" version line.
    private func linuxDistroLabel(_ status: MacVMBaseStatus) -> String {
        if let v = status.osVersion, !v.isEmpty { return "hydrangeaOS \(v)" }
        return "hydrangeaOS"
    }

    // MARK: - Shared sections (apply across both guests)

    @ViewBuilder private var computerUseSection: some View {
            Section("Computer use") {
                // The two kinds of computer use, applied to whichever guests are enabled. Semantic
                // understanding builds on kernel-level use, so it only appears once that's on.
                Toggle("Kernel-level use", isOn: kernelUseBothBinding)
                    .disabled(!anyServiceEnabled || !supported)
                if kernelUseBoth {
                    Toggle("Semantic understanding", isOn: semanticBothBinding)
                        .disabled(!anyServiceEnabled || !supported)
                    LearnMoreLink(url: SupportURL.computerUse)
                }

                Picker("Default computer use VM type", selection: $defaultComputerUseVMType) {
                    ForEach(ComputerUseVMType.allCases, id: \.rawValue) { type in
                        Text(type.label).tag(type.rawValue)
                    }
                }
                .disabled(!supported)

                Toggle("Let agents create lightweight containers for simpler work",
                    isOn: $agentContainersEnabled)

                Toggle("Automatically open VM monitors", isOn: $autoOpenVMMonitors)
                    .disabled(!anyServiceEnabled || !supported)
                Text("Shows the open chat's VM screen in the right column while it has a VM running, "
                    + "and closes it again when you switch to a chat without one.")
                    .settingsCaption()

                Toggle("Float VM monitors in Picture in Picture", isOn: $pipVMMonitors)
                    .disabled(!anyServiceEnabled || !supported)
                    .onChange(of: pipVMMonitors) { _, on in
                        if !on { VMMonitorPiPController.shared.hide() }  // retract immediately
                    }
                Text("Keeps the open chat's VM screen in a small window that floats above all other "
                    + "windows — even other apps — while it has a VM running. Look-only: it never "
                    + "captures your mouse or keyboard.")
                    .settingsCaption()
            }
    }

    /// Design-only preview of the Linux base "Packages…" panel: many ways to customize what's baked
    /// into the base image, all disabled until the backing is implemented.
    private struct LinuxPackagesSheet: View {
        @Environment(\.dismiss) private var dismiss
        @State private var aptPackages = ""
        @State private var snapPackages = ""
        @State private var pipPackages = ""
        @State private var repositories = ""
        @State private var provisioningScript = ""

        var body: some View {
            VStack(spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Linux base packages").font(.headline)
                        Text("Customize what's baked into the Linux base image.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("Coming soon")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(.quaternary))
                }
                .padding(16)

                Divider()

                Form {
                    Section("System packages") {
                        TextField("APT packages", text: $aptPackages, prompt: Text("git, build-essential, jq"))
                        TextField("Snap packages", text: $snapPackages, prompt: Text("code, chromium"))
                    }
                    Section("Language packages") {
                        TextField("pip packages", text: $pipPackages, prompt: Text("numpy, requests"))
                    }
                    Section("Repositories") {
                        TextField("APT repositories / PPAs", text: $repositories,
                            prompt: Text("ppa:deadsnakes/ppa"))
                        Button {
                        } label: {
                            Label("Import package list…", systemImage: "square.and.arrow.down")
                        }
                    }
                    Section("Custom provisioning") {
                        TextEditor(text: $provisioningScript)
                            .frame(minHeight: 80)
                            .font(.system(.caption, design: .monospaced))
                        Text("Runs during the base build, after packages are installed.")
                            .settingsCaption()
                    }
                }
                .formStyle(.grouped)
                .disabled(true)   // design-only: nothing here is wired up yet

                Divider()

                HStack {
                    Spacer()
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                }
                .padding(16)
            }
            .frame(width: 460, height: 560)
        }
    }

    @ViewBuilder private var resourcesSection: some View {
            Section("Per-session VM resources") {
                Stepper("CPUs: \(vmCPUs)", value: $vmCPUs, in: 1...32)
                Stepper("Memory: \(vmMemoryGiB) GB", value: $vmMemoryGiB, in: 2...128)
                Stepper(
                    "Max concurrent VMs: \(maxConcurrentTotal)", value: $maxConcurrentTotal, in: 1...16)
                Stepper(
                    "Max concurrent macOS VMs: \(maxConcurrent)", value: $maxConcurrent, in: 1...8)
                Text("The first limit counts macOS and Linux guests together; each guest holds its full "
                    + "memory while it runs. The second counts macOS guests only, because macOS caps how "
                    + "many run at once (2 on recent releases). A macOS guest needs room under both. "
                    + "Extra agents queue for a VM rather than failing.")
                    .settingsCaption()
            }
            .disabled((!serviceEnabled && !linuxServiceEnabled) || !supported)
    }

    @ViewBuilder private var runningNowSection: some View {
        if !runningVMs.isEmpty {
            Section("Running now") {
                ForEach(runningVMs, id: \.name) { vm in
                    // Prefer the NAT IP when the guest has one, but never let a missing IP read as
                    // "booting…" — the vsock control plane leaves a fully-ready guest with no lease, so
                    // fall back to the real readiness state instead of the (absent) IP.
                    LabeledContent(vm.name, value: vm.ipAddress ?? (vm.booting ? "booting…" : "running"))
                }
            }
        } else {
            Section("Running now") {
                Text("No virtual machines are running right now.")
                    .settingsCaption()
            }
        }
    }

    // MARK: - Included apps (baked into the base image's /Applications)

    /// One row in the "Included apps" list: the app's Finder icon, its name, its full path, and a
    /// remove control.
    @ViewBuilder
    private func includedAppRow(_ path: String) -> some View {
        HStack(spacing: 10) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                .resizable()
                .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(Self.appDisplayName(path)).font(.callout)
                Text(path)
                    .font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Button {
                removeApp(path)
            } label: {
                Image(systemName: "minus.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Remove")
        }
    }

    /// The user-facing app name (bundle name minus the `.app` extension).
    private static func appDisplayName(_ path: String) -> String {
        ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    }

    /// Add dragged/browsed URLs, keeping only existing `.app` bundles and de-duplicating against the
    /// current list. Returns whether anything was accepted (also the `.dropDestination` result).
    @discardableResult
    private func addApps(_ urls: [URL]) -> Bool {
        let fm = FileManager.default
        let apps = urls.filter {
            $0.pathExtension.lowercased() == "app" && fm.fileExists(atPath: $0.path)
        }
        guard !apps.isEmpty else { return false }
        var updated = bundledApps
        for url in apps where !updated.contains(url.path) {
            updated.append(url.path)
        }
        guard updated != bundledApps else { return false }
        bundledApps = updated
        MacVMSettings.setBundledAppPaths(bundledApps)
        return true
    }

    /// Drop an app from the include list (does not touch the source bundle on disk).
    private func removeApp(_ path: String) {
        bundledApps.removeAll { $0 == path }
        MacVMSettings.setBundledAppPaths(bundledApps)
    }

    /// Copy the configured apps into every running VM over vsock (no rebuild), surfacing the outcome.
    private func pushAppsToRunningVMs() async {
        pushingApps = true
        appPushStatus = nil
        defer { pushingApps = false }
        appPushStatus = await store.pushIncludedAppsToRunningMacVMs()
    }

    /// Inject the configured apps into the existing base image (boot → copy → power off), so new VMs
    /// include them without a full rebuild. Refreshes base status afterward.
    private func addAppsToBase() async {
        addingToBase = true
        // Live status while the (multi-minute) boot → copy → power-off runs: the base image also
        // appears in the sidebar's Virtual Machines section while this is in flight.
        baseAddStatus = "Booting the base image to install apps — this can take a few minutes. "
            + "It appears in the sidebar under Virtual Machines while it runs."
        defer { addingToBase = false }
        baseAddStatus = await store.addIncludedAppsToMacVMBase()
        baseStatus = await store.macVMBaseStatus()
    }

    /// Install the selected common packages into every running VM over vsock (no rebuild).
    private func pushPackagesToRunningVMs() async {
        pushingPackages = true
        packagePushStatus = nil
        defer { pushingPackages = false }
        packagePushStatus = await store.pushSelectedPackagesToRunningMacVMs()
    }

    /// Install the selected common packages into the existing base image (boot → install → power off),
    /// so new VMs include them without a full rebuild. Refreshes base status afterward.
    private func addPackagesToBase() async {
        addingPackagesToBase = true
        packageAddStatus = "Booting the base image to install packages — this can take a few minutes. "
            + "It appears in the sidebar under Virtual Machines while it runs."
        defer { addingPackagesToBase = false }
        packageAddStatus = await store.addSelectedPackagesToMacVMBase()
        baseStatus = await store.macVMBaseStatus()
    }

    /// Browse for one or more `.app` bundles to include, defaulting to `/Applications`.
    private func chooseApps() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.application]
        panel.treatsFilePackagesAsDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.message = "Choose “.app” bundles to include in the macOS VM base image"
        panel.prompt = "Add"
        // `begin()`, not `runModal()`: no nested modal run loop on the main thread.
        Task { if await panel.begin() == .OK { addApps(panel.urls) } }
    }

    // MARK: - Guest image

    /// The base always installs the latest macOS release the host supports. Clears the state left by
    /// the retired guest-image picker (its macOS 27 developer-beta pin) and any stale manual
    /// restore-source overrides from the removed "Advanced" panel so they can't silently pin a version.
    private func reconcileBaseImageChoice() {
        UserDefaults.standard.removeObject(forKey: MacVMSettings.basePrebuiltPathKey)
        UserDefaults.standard.removeObject(forKey: MacVMSettings.restoreImagePathKey)
        MacVMSettings.retireRestoreImagePicker()
    }

    /// Post-build status: exec-ready vs. fully computer-use-ready. Semantic AX ships in the base
    /// image and its grants are written automatically during the build, so once the base is
    /// provisioned everything — builds, computer use, and semantic AX — is ready.
    @ViewBuilder
    private func baseStatusView(_ status: MacVMBaseStatus) -> some View {
        // Computer use works host-side on any installed base; a fully provisioned base adds the toolchain.
        if status.provisioned {
            Label("Ready — builds + computer use + semantic AX.", systemImage: "checkmark.seal.fill")
                .font(.caption).foregroundStyle(.green)
        } else {
            Label("Computer use ready. Toolchain provisioning incomplete — rebuild.",
                systemImage: "checkmark.circle").font(.caption)
        }
    }

    private func runBaseBuild() async {
        building = true
        buildError = nil
        defer { building = false }
        do {
            try await store.buildMacVMBaseImage(localRestoreImagePath: nil)
        } catch {
            buildError = "\(error)"
        }
    }

    /// Re-run only the MDM enrollment/policy pass against the existing base. Shares `building` so the
    /// panel's controls stay consistent while a guest is booted; the error surfaces in the same place a
    /// build error does, because to the operator this is the same kind of failure.
    private func runMDMRevalidation() async {
        building = true
        buildError = nil
        defer { building = false }
        do {
            try await store.revalidateMacVMBaseMDMPolicy()
        } catch {
            buildError = "\(error)"
        }
        baseStatus = await store.macVMBaseStatus()
    }

    /// Kick off the Linux base build. `linuxBuilding` routes the shared progress bar to the Linux
    /// section (only one base builds at a time).
    private func runLinuxBaseBuild() async {
        linuxBuilding = true
        linuxBuildError = nil
        defer { linuxBuilding = false }
        do {
            try await store.buildLinuxVMBaseImage()
        } catch {
            linuxBuildError = "\(error)"
        }
        linuxBaseStatus = await store.linuxVMBaseStatus()
    }

    /// Delete the installed Linux base so the next build rebuilds from scratch.
    private func deleteLinuxBaseImage() async {
        linuxDeleting = true
        linuxBuildError = nil
        defer { linuxDeleting = false }
        do {
            try await store.deleteLinuxVMBaseImage()
            linuxBaseStatus = await store.linuxVMBaseStatus()
        } catch {
            linuxBuildError = "\(error)"
        }
    }

    /// Force-cancel whatever the base is doing — a hung provisioning pass, or a guest held open after a
    /// failed MDM pass — without deleting anything. Reports what was released in the same place a build
    /// error appears, because "nothing was holding the base" is itself the answer when a run looks stuck.
    private func forceCancelBaseWork() async {
        buildError = nil
        let summary = await store.forceCancelMacVMBaseWork()
        building = false
        baseProgress = nil
        buildError = summary
        baseStatus = await store.macVMBaseStatus()
    }

    /// Delete the installed base (and cached restore image) so the next build reinstalls macOS from
    /// scratch. Force-cancels any in-flight pass first — the store defaults `force` to true — so this
    /// cannot be refused by a wedged build. Refreshes status immediately so the panel flips back to
    /// "Build base image".
    private func deleteBaseImage(includingRestoreImages: Bool) async {
        deleting = true
        buildError = nil
        defer { deleting = false }
        do {
            try await store.deleteMacVMBaseImage(includingRestoreImages: includingRestoreImages)
            // The cancelled pass may still be unwinding; drop the local build state so the panel does
            // not keep rendering a checklist for a build that no longer owns anything.
            building = false
            baseProgress = nil
            baseStatus = await store.macVMBaseStatus()
            baseOSVersion = await store.macVMBaseOSVersion()
        } catch {
            buildError = "\(error)"
        }
    }

    /// Poll base-build progress + the live VM list while the tab is open.
    private func poll() async {
        while !Task.isCancelled {
            let progress = await store.macVMBaseProgress()
            recordBuildPhase(progress)
            baseProgress = progress
            // Re-derive which section the shared build belongs to from engine state, not just the
            // view-local flags: those are set optimistically on click but reset to `false` whenever the
            // user navigates out of and back into Settings (the tab's `@State` is torn down), which used
            // to make an in-flight build's progress vanish — or worse, a live Linux build re-render under
            // the macOS section. The engine flag outlives the view, so a returning tab re-adopts it.
            let buildingGuest = await store.macVMBaseBuildGuest()
            building = buildingGuest == .macOS
            linuxBuilding = buildingGuest == .linux
            // The build ended (surface detached, monitor auto-hidden) — reset the toggle to match.
            if progress == nil, observingBaseVM {
                observingBaseVM = false
                await store.setMacVMBaseObserver(visible: false)
            }
            runningVMs = await store.runningMacVMs()
            baseOSVersion = await store.macVMBaseOSVersion()
            baseStatus = await store.macVMBaseStatus()
            linuxBaseStatus = await store.linuxVMBaseStatus()
            try? await Task.sleep(for: .seconds(2))
        }
    }

    /// Grow (or reset) the observed-phase checklist. Phases are reported one at a time and advance
    /// monotonically, so appending each newly-seen phase preserves build order; a `nil` progress
    /// (no build running) clears the list for the next run.
    private func recordBuildPhase(_ progress: MacVMBaseProgress?) {
        guard let progress else {
            if !seenBuildPhases.isEmpty { seenBuildPhases = [] }
            return
        }
        if !seenBuildPhases.contains(progress.phase) {
            seenBuildPhases.append(progress.phase)
        }
    }

    /// One row in the build checklist: a green check for a completed stage, or the stage label plus
    /// an animated linear bar (indeterminate, or determinate when the phase reports a fraction) for
    /// the stage in progress.
    @ViewBuilder
    private func buildStageRow(
        _ phase: MacVMBaseProgress.Phase, os: GuestOS, active: Bool, fraction: Double?,
        detail: String? = nil
    ) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: active ? "circle.fill" : "checkmark.circle.fill")
                .font(.caption2)
                .foregroundStyle(active ? AnyShapeStyle(.tint) : AnyShapeStyle(.green))
                .frame(width: 14)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 4) {
                Text(MacVMBaseProgress(phase: phase).label(for: os))
                    .font(.caption)
                    .fontWeight(active ? .semibold : .regular)
                    .foregroundStyle(active ? .primary : .secondary)
                if active {
                    if let fraction {
                        ProgressView(value: fraction).progressViewStyle(.linear)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                    if let detail, !detail.isEmpty {
                        Text(detail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }
}

/// The Disk Space tab: one button that drains, on demand, every storage backlog Nucleic's
/// background maintenance only nibbles at.
///
/// It exists because the storage reclaimers shipped forward-looking. Session compression, container
/// clone reclamation and Hydrangea shard collection each began the day they landed and none went
/// back for what was already on disk — and their steady-state pacing (a couple of chats a minute,
/// one project's shards an hour) is tuned to stay invisible on a Mac someone is working on, not to
/// chew through a year of accumulation. An install that predates any of them can be carrying many
/// gigabytes those very fixes were written to prevent. This is where you ask for it back.
///
/// Every retention *policy* stays where it belongs — sandbox clones on the Sandbox tab, chat
/// storage under Hydrangea → Storage. The one setting that does live here is *where* the storage
/// is: the question "how much disk is Nucleic using" and the answer "put it on the other drive"
/// belong on the same screen, and `StorageLocationsSection` is that answer.
private struct DiskSpaceSettingsTab: View {
    @Environment(AppStore.self) private var store

    /// The user's chosen idle window for packing a chat's storage, read *without* the All-Copies
    /// gate `resolvedInterval(mode:)` applies. That gate answers "should this Mac take compression
    /// on by itself?", which is a different question from whether the user may ask for it: on an
    /// Optimized-storage Mac the background sweep is nil and the backlog never drains, and this
    /// button is exactly the explicit request that should. "Never" still means never.
    private var compressionInterval: TimeInterval? { SessionStorageCompressionPolicy.stored.interval }

    private var report: StorageReclamationReport { store.storageReclamation }

    var body: some View {
        Form {
            Section("Reclaim disk space") {
                Text("Nucleic reclaims storage as it goes — packing idle chats, deleting unused "
                     + "sandbox filesystems, collecting unreachable Hydrangea shards — but it does "
                     + "so a little at a time, and each of those reclaimers only started counting "
                     + "from the day it shipped. Run this to sweep the whole backlog at once.")
                    .settingsCaption()

                HStack(spacing: 10) {
                    Button(report.inProgress ? "Cleaning Up…" : "Clean Up") {
                        store.reclaimStorageNow(compressionInterval: compressionInterval)
                    }
                    .disabled(report.inProgress)

                    if report.inProgress {
                        ProgressView().controlSize(.small)
                        Text(report.stage).settingsCaption()
                        Spacer()
                        Button("Stop") { store.cancelStorageReclamation() }
                    }
                }

                if let finishedAt = report.finishedAt, !report.inProgress {
                    resultSummary(finishedAt: finishedAt)
                }
            }

            Section("What this removes") {
                bullet("shippingbox",
                       "Container filesystems for chats you aren't using, and leftover agent "
                       + "scratch boxes. A chat that's open or mid-turn is never touched, and the "
                       + "next turn rebuilds a sandbox from the image.")
                bullet("desktopcomputer",
                       "Virtual machine clones with no live session. Until now these were only "
                       + "reconciled at launch, so a Mac that stays awake for weeks accumulates "
                       + "them — tens of gigabytes each.")
                bullet("circle.dotted.and.circle",
                       "Hydrangea shards nothing can reach any more, across every project at once "
                       + "instead of one project an hour — including the whole store of a project "
                       + "you deleted, which nothing had ever cleaned up.")
                bullet("archivebox",
                       "Archived chats' worktree checkouts, regenerable agent runtime caches, and "
                       + "idle chats' session storage packed into an archive. Branches are kept.")
            }

            Section("What this keeps") {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "checkmark.shield").foregroundStyle(.green)
                    Text("No chat, message or branch is deleted. Everything here is either "
                         + "regenerable or already unreachable, and a packed chat opens exactly as "
                         + "it did before — just slower the first time. Deleting old chats outright "
                         + "is a separate, opt-in setting under Hydrangea → Storage.")
                        .settingsCaption()
                }
            }

            StorageLocationsSection()
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private func resultSummary(finishedAt: Date) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if report.foundNothing {
                Label("Nothing left to reclaim — everything is already packed away.",
                      systemImage: "checkmark.circle")
                    .font(.caption)
            } else {
                Label("Reclaimed \(Self.bytes(report.totalBytesReclaimed))",
                      systemImage: "checkmark.circle.fill")
                    .font(.callout.weight(.medium))
                Text(breakdown).settingsCaption()
            }
            Text("Finished \(finishedAt.formatted(date: .omitted, time: .shortened)).")
                .settingsCaption()
        }
    }

    /// The line under the headline total. Byte figures cover the four storage roots Nucleic
    /// measures; a reclaimed worktree lives in your own repository and isn't weighed, so the total
    /// is a floor rather than an estimate.
    private var breakdown: String {
        var parts: [String] = []
        if report.sessionsCompressed > 0 { parts.append("\(report.sessionsCompressed) chats packed") }
        if report.sessionsRuntimePruned > 0 {
            parts.append("\(report.sessionsRuntimePruned) runtime caches pruned")
        }
        if report.sessionHistoriesCompacted > 0 {
            parts.append("\(report.sessionHistoriesCompacted) chat histories compacted")
        }
        if report.deletedSessionHistoriesRemoved > 0 {
            parts.append("\(report.deletedSessionHistoriesRemoved) deleted chats' histories removed")
        }
        if report.shardProjectsCollected > 0 {
            parts.append("\(report.shardFilesRemoved) shard files from "
                         + "\(report.shardProjectsCollected) projects")
        }
        if report.orphanedProjectStoresEvicted > 0 {
            parts.append("\(report.orphanedProjectStoresEvicted) deleted projects' stores")
        }
        if report.orphanedScratchDirsRemoved > 0 {
            parts.append("\(report.orphanedScratchDirsRemoved) orphaned scratch directories")
        }
        if report.containerBytesReclaimed > 0 {
            parts.append("\(Self.bytes(report.containerBytesReclaimed)) of containers")
        }
        if report.virtualMachineBytesReclaimed > 0 {
            parts.append("\(Self.bytes(report.virtualMachineBytesReclaimed)) of virtual machines")
        }
        return parts.isEmpty ? "Worktree checkouts, which aren't measured." : parts.joined(separator: ", ")
    }

    private func bullet(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 16)
            Text(text).settingsCaption()
        }
    }

    private static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}

/// The Git tab: the Managed Git credential and how git reaches GitHub with it, then connecting a
/// GitHub account (one button, no secrets to mint), then the SSH config that re-supplies any
/// connectivity Managed Git's hermetic ssh would otherwise miss. The credential is always used for
/// Nucleic's own host-side git (cloning a project, pushing a branch, opening a PR) and is always
/// provisioned into sandboxed sessions, which can't reach GitHub without it.
private struct GitSettingsTab: View {
    var body: some View {
        Form {
            GitHubAccessSection()
            GitHubSignInSection()
            ManagedGitSSHConfigSection()
        }
        .formStyle(.grouped)
    }
}

/// Put a value on the general pasteboard. Shared by the Git sections — the sign-in code in one, the
/// Nucleic-managed public key in the other.
private func copyToPasteboard(_ value: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
}

/// Connecting a GitHub account, as its own concern: one button, a browser round-trip, done. It
/// exists so the common case never has to understand Managed Git's modes or hand-craft a personal
/// access token. What it produces *is* an ordinary Managed Git token (same Keychain slot, same
/// provisioning), so signing in here simply configures the section above.
///
/// Kept separate from `GitHubAccessSection` because the two answer different questions: this one is
/// "which GitHub account is Nucleic acting as", that one is "which credential and transport does git
/// use". A user who signs in should never need to open the second.
private struct GitHubSignInSection: View {
    @Environment(AppStore.self) private var store
    @AppStorage(GitHubCredentialSettings.authModeKey) private var modeRaw = GitHubAuthMode.none.rawValue
    /// The GitHub OAuth App client id browser sign-in runs against, when the user supplies their own.
    /// Public (the device flow has no secret), so it's an ordinary preference — see `GitHubOAuth`.
    @AppStorage(GitHubOAuth.clientIDKey) private var oauthClientID = ""

    /// Where browser sign-in is: idle, asking GitHub for a code, or showing the code and polling.
    @State private var phase: Phase = .idle
    /// A failure from the sign-in flow, shown inline under the button.
    @State private var error: String?
    /// The in-flight sign-in, so Cancel can stop the poll loop.
    @State private var task: Task<Void, Never>?
    /// Whether the token Nucleic holds came from a sign-in here (rather than a pasted PAT). Backed by
    /// defaults rather than local state so `GitHubAccessSection` above — which renders the same
    /// Keychain slot — stays in step the instant this changes.
    @AppStorage(GitHubOAuth.signedInKey) private var signedIn = false
    /// The effective token owner. Unlike `signedIn`, this also represents the ephemeral `gh` CLI
    /// fallback and never implies that Nucleic owns or stores that token.
    @State private var tokenSource = GitHubTokenSource.none

    private enum Phase: Equatable {
        case idle
        /// Waiting on the device-code request (a single round-trip, so usually a blink).
        case requesting
        /// GitHub issued a code; showing it while polling for the user's approval.
        case awaiting(GitHubOAuth.DeviceCode)
    }

    /// The OAuth App client id sign-in will use: the user's override, else whatever's baked into the
    /// build, else `nil` (sign-in unconfigured). Resolved through `@AppStorage` rather than
    /// `GitHubOAuth.clientID` so the UI updates live as they paste one in.
    private var resolvedClientID: String? {
        let override = oauthClientID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !override.isEmpty { return override }
        return GitHubOAuth.builtInClientID.isEmpty ? nil : GitHubOAuth.builtInClientID
    }

    var body: some View {
        Section("GitHub") {
            tokenSourceRow
            if signedIn {
                signedInRow
            } else {
                signInControls
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            // Only in the way when sign-in has nothing to run against.
            if resolvedClientID == nil { clientIDEntry }
        }
        // Reconcile the flag against the store: a token cleared from under it (an applied credential
        // bundle, a Keychain reset) must not leave this claiming an account that isn't there.
        .onAppear { signedIn = GitHubOAuth.isSignedIn }
        .task {
            tokenSource = await GitHubCredentialStore.resolveToken().source
            if signedIn { await store.refreshGitHubViewer() }
        }
    }

    @ViewBuilder private var tokenSourceRow: some View {
        switch tokenSource {
        case .stored:
            Label("Signed in via GitHub", systemImage: "checkmark.seal.fill")
                .foregroundStyle(.green)
        case .ghCLI:
            Label("Using GitHub token from gh CLI", systemImage: "terminal.fill")
                .foregroundStyle(.green)
        case .none:
            Label("Not signed in", systemImage: "person.crop.circle.badge.exclamationmark")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var signedInRow: some View {
        HStack {
            Label(
                store.githubViewerLogin.map { "Signed in as \($0)" } ?? "Signed in to GitHub",
                systemImage: "checkmark.seal.fill")
                .foregroundStyle(.green)
            Spacer()
            Button("Sign out", role: .destructive) { signOut() }
        }
        Text("Nucleic holds the token GitHub issued. It authenticates `git` over HTTPS while "
            + "Authentication above is set to Token, and `gh`'s API calls in every mode. Signing out "
            + "discards it.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    /// Browser sign-in via GitHub's device flow (``GitHubOAuth``): Nucleic shows the short user code,
    /// opens GitHub's approval page with it pre-filled, and polls until the user approves — then
    /// stores the issued token in the same Keychain slot a pasted PAT uses.
    @ViewBuilder private var signInControls: some View {
        switch phase {
        case .idle:
            Button { startSignIn() } label: {
                Label("Sign in with GitHub", systemImage: "person.badge.key.fill")
            }
            .disabled(resolvedClientID == nil)
        case .requesting:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Contacting GitHub…").foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { cancelSignIn() }
            }
        case .awaiting(let device):
            VStack(alignment: .leading, spacing: 6) {
                Text("Approve the sign-in in your browser. Nucleic opened GitHub with this code "
                    + "filled in, and copied it to your clipboard in case you need to paste it:")
                HStack(spacing: 8) {
                    Text(device.userCode)
                        .font(.system(.title3, design: .monospaced).weight(.semibold))
                        .textSelection(.enabled)
                    Button("Copy") { copyToPasteboard(device.userCode) }
                    Button("Open GitHub") { openVerificationPage(device) }
                    Spacer()
                    ProgressView().controlSize(.small)
                    Button("Cancel") { cancelSignIn() }
                }
            }
        }
    }

    /// GitHub publishes no shared client id the way Anthropic and OpenAI do for their CLIs, so
    /// sign-in needs an OAuth App. A client id is public (the device flow carries no secret), which
    /// is why this is a plain text field rather than a Keychain-backed one.
    @ViewBuilder private var clientIDEntry: some View {
        LabeledContent("OAuth App client ID") {
            TextField("Ov23li…", text: $oauthClientID)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 220)
        }
        Text("Sign-in uses GitHub's device flow. Register an OAuth App at "
            + "github.com/settings/developers with “Enable Device Flow” turned on, then paste its "
            + "client ID here.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func startSignIn() {
        guard let clientID = resolvedClientID else { return }
        error = nil
        phase = .requesting
        task?.cancel()
        task = Task {
            let oauth = GitHubOAuth(clientID: clientID)
            do {
                let device = try await oauth.requestDeviceCode()
                phase = .awaiting(device)
                // Put the code on the clipboard before opening the page: GitHub pre-fills it from the
                // link, but if anything drops the parameter the user's next instinct — paste — works
                // without them having to reach back to this window first.
                copyToPasteboard(device.userCode)
                openVerificationPage(device)
                finishSignIn(token: try await oauth.pollForToken(device))
            } catch is CancellationError {
                phase = .idle
            } catch {
                phase = .idle
                let detail = (error as? GitHubOAuth.OAuthError)?.description
                    ?? error.localizedDescription
                self.error = "Sign-in failed: \(detail)"
            }
        }
    }

    /// Store the freshly issued token. A user who signed in while no credential was configured
    /// clearly wants Nucleic talking to GitHub, so select token mode for them; a user already on an
    /// SSH or Nucleic-managed key keeps that transport and just gains the API token `gh` wants.
    private func finishSignIn(token: String) {
        GitHubCredentialStore.saveToken(token)
        store.githubCredentialsDidChange()
        if (GitHubAuthMode(rawValue: modeRaw) ?? GitHubAuthMode.none) == GitHubAuthMode.none {
            modeRaw = GitHubAuthMode.token.rawValue
        }
        phase = .idle
        error = nil
        signedIn = true
        tokenSource = .stored
    }

    private func signOut() {
        cancelSignIn()
        GitHubCredentialStore.deleteToken()
        store.githubCredentialsDidChange()
        signedIn = false
        error = nil
        tokenSource = .none
        Task { tokenSource = await GitHubCredentialStore.resolveToken().source }
    }

    private func cancelSignIn() {
        task?.cancel()
        task = nil
        phase = .idle
    }

    private func openVerificationPage(_ device: GitHubOAuth.DeviceCode) {
        guard let url = device.verificationURL else { return }
        NSWorkspace.shared.open(url)
    }
}

/// Extra OpenSSH config for Managed Git's connections to GitHub. Managed Git deliberately ignores
/// the user's real `~/.ssh/config` (to stay off their personal keys and ssh-agent), which also drops
/// any connectivity directives there — so this section lets the user re-supply just the connectivity
/// they need (a custom `Hostname`/`Port`, a `ProxyCommand`…). Identity/agent directives are ignored:
/// Managed Git always uses its own key. Applies to host and sandbox ssh alike, and only in the SSH /
/// Nucleic-managed-key modes (it's inert for token/none).
private struct ManagedGitSSHConfigSection: View {
    @Environment(AppStore.self) private var store
    @AppStorage(GitHubCredentialSettings.sshConfigKey) private var sshConfig = ""

    var body: some View {
        Section("SSH config") {
            TextEditor(text: $sshConfig)
                .font(.system(.caption, design: .monospaced))
                .frame(minHeight: 80)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(.quaternary))
        }
        // Part of the Managed Git configuration that converges across the user's Macs.
        .onChange(of: sshConfig) { _, _ in store.managedGitDidChange() }
    }
}

/// The app-level Managed Git credential. It's always used for Nucleic's own host-side `git`
/// (cloning a project, pushing a branch, opening a PR) — pinned via SSH `IdentitiesOnly` so the
/// host never falls back to the user's personal `~/.ssh` keys — and is always injected into
/// sandboxed sessions, which can't do the work without it. The secret lives in Nucleic’s secret
/// store (via `GitHubCredentialStore`), never in UserDefaults; only the mode and flags are plain
/// preferences. The Nucleic-managed key never surfaces its private half — only its public key can
/// be copied or exported.
private struct GitHubAccessSection: View {
    @Environment(AppStore.self) private var store
    @AppStorage(GitHubCredentialSettings.authModeKey) private var modeRaw = GitHubAuthMode.none.rawValue
    @AppStorage(GitHubCredentialSettings.signCommitsKey) private var signCommits = false
    @AppStorage(GitHubCredentialSettings.ghForceSSHKey) private var ghForceSSH = false
    @AppStorage(GitHubCredentialSettings.gitForceSSHKey) private var gitForceSSH = false
    /// Optional overrides for the git identity a Nucleic-managed key commits as. Empty name → the
    /// default "Nucleic"; empty email → keep the repo's own `user.email` (so GitHub can verify the
    /// commit against the account whose signing key the managed key is).
    @AppStorage(GitHubCredentialSettings.managedCommitNameKey) private var commitName = ""
    @AppStorage(GitHubCredentialSettings.managedCommitEmailKey) private var commitEmail = ""
    /// Whether the stored token came from the GitHub section's sign-in. Shared with that section
    /// through defaults, so this one shows "Signed in to GitHub" instead of offering to clear a
    /// credential the user never pasted.
    @AppStorage(GitHubOAuth.signedInKey) private var signedIn = false
    /// Per-Mac override: with the mode off, don't adopt another Mac's active configuration.
    @AppStorage(GitHubCredentialSettings.keepManagedGitOffKey) private var keepOff = false

    /// Draft input for the secret being entered; never pre-filled from the Keychain (we don't
    /// read secrets back into the UI). `tokenStored` / `keyStored` reflect whether one is saved.
    @State private var tokenDraft = ""
    @State private var keyDraft = ""
    /// A filesystem path to load a key from (the file-picker fills this; it can also be typed).
    @State private var pathDraft = ""
    /// Passphrase for an encrypted key being saved. Taken verbatim (never trimmed).
    @State private var passphraseDraft = ""
    @State private var tokenStored = false
    @State private var keyStored = false
    @State private var passphraseStored = false
    /// A validation complaint about the pasted/loaded SSH key (not a real private key, or
    /// encrypted-without-a-passphrase).
    @State private var keyWarning: String?
    /// The Nucleic-managed public key, when one has been generated; drives the `.managed` UI.
    @State private var managedPublicKey: String?
    /// A failure from generating the managed key.
    @State private var managedError: String?

    private var mode: GitHubAuthMode { GitHubAuthMode(rawValue: modeRaw) ?? .none }

    var body: some View {
        Section("Managed Git") {
            Picker("Authentication", selection: $modeRaw) {
                Text("None").tag(GitHubAuthMode.none.rawValue)
                Text("Token (HTTPS)").tag(GitHubAuthMode.token.rawValue)
                Text("SSH key").tag(GitHubAuthMode.ssh.rawValue)
                Text("Nucleic-managed key").tag(GitHubAuthMode.managed.rawValue)
            }

            switch mode {
            case .none:
                // Nothing to configure — the GitHub section below is where a user without a
                // credential is meant to start.
                Text("Nucleic reaches only public repositories until a credential is configured.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Keep Managed Git off on this Mac", isOn: $keepOff)
                Text(keepOff
                    ? "An active configuration from another Mac is not adopted while Managed Git is off on this Mac."
                    : "Otherwise, the next active configuration from another Mac is adopted and switches Managed Git back on.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .token:
                tokenControls
            case .ssh:
                sshKeyEntry
                sshOptions
            case .managed:
                managedKeyEntry
                commitIdentityEntry
                sshOptions
            }
            Text("This configuration — including the Nucleic-managed key — is kept in step with "
                + "your other Macs, sealed end-to-end so only your devices can read it.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onAppear {
            refreshStoredFlags()
            managedPublicKey = ManagedSSHKey.publicKey
        }
        // Every Managed Git preference is part of the identity that converges across the user's
        // Macs, so each edit mints a new revision and fans it out. `managedGitDidChange` is
        // debounced (these fire per keystroke) and content-gated, so the write a *landing* peer
        // bundle makes to these same defaults finds the fingerprint already current and stops
        // there rather than bouncing a "newer" revision back.
        .onChange(of: modeRaw) { _, _ in store.managedGitDidChange() }
        .onChange(of: signCommits) { _, _ in store.managedGitDidChange() }
        .onChange(of: ghForceSSH) { _, _ in store.managedGitDidChange() }
        .onChange(of: gitForceSSH) { _, _ in store.managedGitDidChange() }
        .onChange(of: commitName) { _, _ in store.managedGitDidChange() }
        .onChange(of: commitEmail) { _, _ in store.managedGitDidChange() }
    }

    // MARK: Token

    @ViewBuilder private var tokenControls: some View {
        tokenEntry()
    }

    /// Save/clear UI for the stored PAT. Backed by the one Keychain token slot, so the same secret
    /// serves token mode (git + gh) and SSH mode (gh API) — and it's the slot the GitHub section's
    /// sign-in fills, so this reads "Signed in to GitHub" when that's where the token came from
    /// rather than offering to clear a credential the user never pasted.
    @ViewBuilder private func tokenEntry() -> some View {
        if signedIn {
            Label("Signed in to GitHub", systemImage: "checkmark.seal.fill")
                .foregroundStyle(.green)
            Text("Using the token from the GitHub section below. Sign out there to replace it.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if tokenStored {
            storedRow(label: "Token saved") {
                GitHubCredentialStore.deleteToken()
                store.githubCredentialsDidChange()
                store.managedGitDidChange()
                refreshStoredFlags()
            }
        } else {
            SecureField("Personal access token", text: $tokenDraft)
            Button("Save token") {
                GitHubCredentialStore.saveToken(tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines))
                store.githubCredentialsDidChange()
                store.managedGitDidChange()
                // A hand-pasted token supersedes whatever sign-in left behind, so the GitHub section
                // must stop claiming an account connection for it.
                signedIn = false
                tokenDraft = ""
                refreshStoredFlags()
            }
            .disabled(tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    // MARK: SSH (user-supplied key)

    @ViewBuilder private var sshKeyEntry: some View {
        if keyStored {
            storedRow(label: passphraseStored ? "SSH key saved (with passphrase)" : "SSH key saved") {
                GitHubCredentialStore.deleteSSHPrivateKey()
                GitHubCredentialStore.deleteSSHPassphrase()
                store.managedGitDidChange()
                refreshStoredFlags()
            }
        } else {
            TextEditor(text: $keyDraft)
                .font(.system(.caption, design: .monospaced))
                .frame(minHeight: 90)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(.quaternary))
            HStack {
                Button("Choose File…") { chooseKeyFile() }
                TextField("or type a key path", text: $pathDraft)
                    .textFieldStyle(.roundedBorder)
                Button("Load") { loadKey(from: pathDraft) }
                    .disabled(pathDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            SecureField("Passphrase (only if the key is encrypted)", text: $passphraseDraft)
            if let keyWarning {
                Label(keyWarning, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Button("Save SSH key") { saveSSHKey() }
                .disabled(keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func saveSSHKey() {
        let key = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.contains("PRIVATE KEY") else {
            keyWarning = "That doesn't look like an OpenSSH private key (expected a "
                + "“-----BEGIN … PRIVATE KEY-----” block)."
            return
        }
        // Passphrases can contain meaningful whitespace, so take the field verbatim.
        let passphrase = passphraseDraft
        if key.contains("ENCRYPTED") && passphrase.isEmpty {
            keyWarning = "This key is passphrase-protected. Enter its passphrase below so the "
                + "sandbox can unlock it non-interactively."
            return
        }
        keyWarning = nil
        GitHubCredentialStore.saveSSHPrivateKey(key)
        if passphrase.isEmpty {
            GitHubCredentialStore.deleteSSHPassphrase()
        } else {
            GitHubCredentialStore.saveSSHPassphrase(passphrase)
        }
        keyDraft = ""
        passphraseDraft = ""
        pathDraft = ""
        store.managedGitDidChange()
        refreshStoredFlags()
    }

    /// Open a file picker for a private key and load its contents into the editor. `~/.ssh` is
    /// hidden, so show hidden files.
    private func chooseKeyFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.message = "Choose an OpenSSH private key"
        // `begin()`, not `runModal()`: no nested modal run loop on the main thread.
        Task { if await panel.begin() == .OK, let url = panel.url { loadKey(from: url.path) } }
    }

    /// Read a private key from `path` (tilde-expanded) into the editor, where the usual Save flow
    /// validates it. We don't save straight from disk so the user can confirm/add a passphrase first.
    private func loadKey(from path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let expanded = (trimmed as NSString).expandingTildeInPath
        do {
            keyDraft = try String(contentsOfFile: expanded, encoding: .utf8)
            pathDraft = ""
            keyWarning = nil
        } catch {
            keyWarning = "Couldn't read a key from \(expanded): \(error.localizedDescription)"
        }
    }

    // MARK: Nucleic-managed key

    @ViewBuilder private var managedKeyEntry: some View {
        if let pub = managedPublicKey {
            Label("Key generated", systemImage: "checkmark.seal.fill")
                .foregroundStyle(.green)
            Text(pub)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 4).fill(.quaternary.opacity(0.4)))
            HStack {
                Button("Copy public key") { copyToPasteboard(pub) }
                Button("Export…") { exportPublicKey(pub) }
                Spacer()
                Button("Regenerate", role: .destructive) { generateManagedKey() }
                Button("Remove", role: .destructive) {
                    ManagedSSHKey.delete()
                    managedPublicKey = nil
                    store.managedGitDidChange()
                }
            }
        } else {
            Button("Generate Nucleic-managed key") { generateManagedKey() }
            if let managedError {
                Label(managedError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    // MARK: Managed commit identity (author/committer overrides)

    /// Overrides for the git identity a Nucleic-managed key commits as. By default a managed-key
    /// commit is authored as "Nucleic" but keeps the repo's own `user.email`, so GitHub can verify it
    /// against the account the managed key belongs to. These fields let the user pin a specific
    /// name/email instead; blank means "use the default".
    @ViewBuilder private var commitIdentityEntry: some View {
        LabeledContent("Commit name") {
            TextField("Nucleic", text: $commitName)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 220)
        }
        LabeledContent("Commit email") {
            TextField("your git config email", text: $commitEmail)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 220)
        }
        Text("Commits Nucleic makes with the managed key are authored as this name; a blank email "
            + "keeps the repository's own git email so GitHub can verify them against the account the "
            + "key belongs to.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func generateManagedKey() {
        do {
            managedPublicKey = try ManagedSSHKey.generate()
            managedError = nil
            // The new key is the identity; the user's other Macs adopt it rather than each
            // holding a different one GitHub has never seen.
            store.managedGitDidChange()
        } catch {
            managedError = "Couldn't generate a key: \(error.localizedDescription)"
        }
    }

    private func exportPublicKey(_ pub: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "nucleic-managed.pub"
        panel.canCreateDirectories = true
        // `begin()`, not `runModal()`: no nested modal run loop on the main thread.
        Task {
            if await panel.begin() == .OK, let url = panel.url {
                try? (pub + "\n").write(to: url, atomically: true, encoding: .utf8)
            }
        }
    }

    // MARK: Shared SSH options (apply to both .ssh and .managed)

    @ViewBuilder private var sshOptions: some View {
        Toggle("Sign commits with this SSH key", isOn: $signCommits)

        Toggle("Force gh to use SSH", isOn: $ghForceSSH)

        Toggle("Restrict git to SSH for GitHub", isOn: $gitForceSSH)

        Text("API token for gh (optional)")
            .font(.callout.weight(.medium))
        tokenEntry()
    }

    // MARK: Helpers

    @ViewBuilder private func storedRow(label: String, clear: @escaping () -> Void) -> some View {
        HStack {
            Label(label, systemImage: "checkmark.seal.fill")
                .foregroundStyle(.green)
            Spacer()
            Button("Clear", role: .destructive, action: clear)
        }
    }

    private func refreshStoredFlags() {
        tokenStored = !(GitHubCredentialStore.loadToken() ?? "").isEmpty
        keyStored = !(GitHubCredentialStore.loadSSHPrivateKey() ?? "").isEmpty
        passphraseStored = !(GitHubCredentialStore.loadSSHPassphrase() ?? "").isEmpty
    }
}

/// Nucleic Control: repos Nucleic clones under `~/.nucleic/control/` and manages end-to-end
/// (shared sandbox container, the `git` interceptor, autoship-eligible). Requires the container
/// service (Sandbox tab).
private struct ControlSettingsTab: View {
    @Environment(AppStore.self) private var store

    @AppStorage(ModelCatalog.defaultAutoKey) private var defaultAuto = false
    @AppStorage(ModelCatalog.defaultAutoShipKey) private var defaultAutoShip = false
    @AppStorage(ContainerServiceSettings.nvrsionByDefaultKey) private var nvrsionByDefault = false
    @AppStorage(ContainerServiceSettings.controlContainerCPUsKey)
    private var controlCPUs = ContainerServiceSettings.defaultControlContainerCPUs
    @AppStorage(ContainerServiceSettings.controlContainerMemoryGiBKey)
    private var controlMemoryGiB = ContainerServiceSettings.recommendedControlContainerMemoryGiB()
    @AppStorage(ContainerServiceSettings.controlAuthModeKey)
    private var authMode = ControlAuthMode.oauth.rawValue
    @AppStorage(ContainerServiceSettings.codexControlAuthModeKey)
    private var codexAuthMode = ControlAuthMode.oauth.rawValue
    @AppStorage(ContainerServiceSettings.grokControlAuthModeKey)
    private var grokAuthMode = ControlAuthMode.oauth.rawValue
    @AppStorage(ContainerServiceSettings.splitControlContainersByBackendKey)
    private var splitContainersByBackend = false
    @AppStorage(ContainerServiceSettings.memoryManagementKey)
    private var memoryManagement = MemoryManagementLevel.conservative.rawValue
    @AppStorage(ContainerServiceSettings.commandTracingEnabledKey)
    private var commandTracing = false
    @AppStorage(ContainerServiceSettings.autoCheckImageUpdatesKey)
    private var autoCheckImageUpdates = true
    /// Draft for the API-key entry field (write-only — the stored key is never read back into UI).
    @State private var apiKeyDraft = ""
    /// Whether a key is currently in the Keychain, for the "Key saved" / Clear affordances.
    @State private var keySaved = ControlAPIKeyStore.hasKey
    /// Codex API-key draft + saved-state, siblings of the Claude ones above.
    @State private var codexAPIKeyDraft = ""
    @State private var codexKeySaved = CodexControlAPIKeyStore.hasKey
    /// Grok (xAI) API-key draft + saved-state, the third sibling.
    @State private var grokAPIKeyDraft = ""
    @State private var grokKeySaved = XAIControlAPIKeyStore.hasKey

    /// True while a force-recreation is in flight, to disable the button and show progress.
    @State private var recreating = false
    /// True while a memory-reclaiming restart is in flight.
    @State private var restarting = false
    /// True while an on-demand "Reclaim memory now" pass is in flight.
    @State private var reclaiming = false
    /// True while an in-place "Check for updates" (agent-CLI refresh) is in flight.
    @State private var checkingUpdates = false
    /// Result of the last "Check for updates" run, presented in a confirmation alert. `nil` hides it.
    @State private var updateResults: [AgentCLIUpdateResult]?
    /// The mesh-wide credential deletion awaiting the user's confirm; nil hides the dialog.
    /// Deletion tombstones the kind on every mesh member, so it always confirms first.
    @State private var pendingMeshDelete: MeshCredentialDelete?

    /// One mesh-wide deletion candidate (kind + what to call it in the confirm dialog).
    private struct MeshCredentialDelete: Identifiable {
        let kind: CredentialKind
        let label: String
        var id: String { kind.rawValue }
    }

    /// Upper bound for the memory stepper: this Mac's total physical RAM. `--memory` is a ceiling
    /// the VM grows into, so allocating more than the host has would be meaningless.
    private var maxControlMemoryGiB: Int {
        max(1, Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824))
    }

    var body: some View {
        Form {
            Section("Nucleic Control") {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "lock.shield").foregroundStyle(.secondary)
                    Text("Nucleic Control is on for every project — new and cloned projects are "
                         + "created under ~/.nucleic/control/ and run in Nucleic's managed sandbox.")
                        .font(.caption)
                }

                // The coupling lives in the binding, so only a click here turns Auto on: an Autoship
                // value another Mac set (Track S, S2) writes the defaults without it. The derived
                // Auto write is not an edit of the user's, so it is not published either.
                Toggle("Enable Autoship on new chats by default", isOn: Binding(
                    get: { defaultAutoShip },
                    set: { enabled in
                        defaultAutoShip = enabled
                        if enabled {  // shipping implies autonomous
                            store.suppressSharedPreferencePublishing { defaultAuto = true }
                        }
                        store.defaultAuto = defaultAuto
                        store.defaultAutoShip = enabled
                    }))
                LearnMoreLink("What is Nucleic Control?", url: SupportURL.nucleicControl)
            }

            Section {
                Toggle("Use nvrsion for new Control projects", isOn: $nvrsionByDefault)
            } header: {
                HStack(spacing: 6) {
                    Text("nvrsion")
                    Text("BETA")
                        .font(.caption2).bold()
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(AppTheme.hairline, in: .capsule)
                }
            }

            Section("Container authentication") {
                Picker("Authenticate Claude with", selection: $authMode) {
                    Text("Claude subscription (OAuth)").tag(ControlAuthMode.oauth.rawValue)
                    Text("Anthropic API key").tag(ControlAuthMode.apiKey.rawValue)
                }

                if authMode == ControlAuthMode.apiKey.rawValue {
                    SecureField("sk-ant-…", text: $apiKeyDraft)
                    HStack(spacing: 10) {
                        Button("Save Key") {
                            if ControlAPIKeyStore.save(apiKeyDraft) {
                                keySaved = ControlAPIKeyStore.hasKey
                                store.providerCredentialEstablished(.anthropicAPIKey)
                            }
                            apiKeyDraft = ""
                        }
                        .disabled(apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        // No local-only Clear: the key syncs to every Mac, so a peer would put it
                        // straight back. Removal is "Delete key on all devices…" below.
                        if keySaved {
                            Label("Key saved", systemImage: "checkmark.seal.fill")
                                .foregroundStyle(.green).font(.caption)
                        }
                    }
                    if keySaved {
                        Button("Delete key on all devices…", role: .destructive) {
                            pendingMeshDelete = MeshCredentialDelete(
                                kind: .anthropicAPIKey, label: "Anthropic API key")
                        }
                    }
                } else {
                    Button("Sign out of Claude on all devices…", role: .destructive) {
                        pendingMeshDelete = MeshCredentialDelete(
                            kind: .claudeOAuth, label: "Claude sign-in")
                    }
                }

                Picker("Authenticate Codex with", selection: $codexAuthMode) {
                    Text("ChatGPT subscription (OAuth)").tag(ControlAuthMode.oauth.rawValue)
                    Text("OpenAI API key").tag(ControlAuthMode.apiKey.rawValue)
                }

                if codexAuthMode == ControlAuthMode.apiKey.rawValue {
                    SecureField("sk-…", text: $codexAPIKeyDraft)
                    HStack(spacing: 10) {
                        Button("Save Key") {
                            if CodexControlAPIKeyStore.save(codexAPIKeyDraft) {
                                codexKeySaved = CodexControlAPIKeyStore.hasKey
                                store.providerCredentialEstablished(.openAIAPIKey)
                            }
                            codexAPIKeyDraft = ""
                        }
                        .disabled(codexAPIKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if codexKeySaved {
                            Label("Key saved", systemImage: "checkmark.seal.fill")
                                .foregroundStyle(.green).font(.caption)
                        }
                    }
                    if codexKeySaved {
                        Button("Delete key on all devices…", role: .destructive) {
                            pendingMeshDelete = MeshCredentialDelete(
                                kind: .openAIAPIKey, label: "OpenAI API key")
                        }
                    }
                } else {
                    HStack(spacing: 10) {
                        Button(store.codexLoginInProgress ? "Signing in\u{2026}" : "Sign in to Codex") {
                            Task { await store.loginCodex() }
                        }
                        .disabled(store.codexLoginInProgress)
                        if store.codexLoginInProgress { ProgressView().controlSize(.small) }
                    }
                    Text("Nucleic signs you in through your browser and writes `~/.codex/auth.json` \u{2014} no separate `codex login` terminal step. The login is kept in sync after each turn and shared to your other devices over Hydrangea.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Sign out of Codex on all devices…", role: .destructive) {
                        pendingMeshDelete = MeshCredentialDelete(
                            kind: .codexAuth, label: "Codex sign-in")
                    }
                }

                Picker("Authenticate Grok with", selection: $grokAuthMode) {
                    Text("x.ai subscription (OAuth)").tag(ControlAuthMode.oauth.rawValue)
                    Text("xAI API key").tag(ControlAuthMode.apiKey.rawValue)
                }

                if grokAuthMode == ControlAuthMode.apiKey.rawValue {
                    SecureField("xai-…", text: $grokAPIKeyDraft)
                    HStack(spacing: 10) {
                        Button("Save Key") {
                            if XAIControlAPIKeyStore.save(grokAPIKeyDraft) {
                                grokKeySaved = XAIControlAPIKeyStore.hasKey
                                store.providerCredentialEstablished(.xaiAPIKey)
                            }
                            grokAPIKeyDraft = ""
                        }
                        .disabled(grokAPIKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if grokKeySaved {
                            Label("Key saved", systemImage: "checkmark.seal.fill")
                                .foregroundStyle(.green).font(.caption)
                        }
                    }
                    Text("Grok prefers a stored sign-in over an API key, so this mode also keeps `~/.grok/auth.json` out of the sandbox \u{2014} the key is what authenticates.")
                        .font(.caption).foregroundStyle(.secondary)
                    if grokKeySaved {
                        Button("Delete key on all devices…", role: .destructive) {
                            pendingMeshDelete = MeshCredentialDelete(
                                kind: .xaiAPIKey, label: "xAI API key")
                        }
                    }
                } else {
                    HStack(spacing: 10) {
                        Button(store.grokLoginInProgress ? "Signing in\u{2026}" : "Sign in to Grok") {
                            Task { await store.loginGrok() }
                        }
                        .disabled(store.grokLoginInProgress)
                        if store.grokLoginInProgress { ProgressView().controlSize(.small) }
                    }
                    Text("Nucleic signs you in through your browser and writes `~/.grok/auth.json` \u{2014} no separate `grok login` terminal step. The login is kept in sync after each turn and shared to your other devices over Hydrangea.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Sign out of Grok on all devices…", role: .destructive) {
                        pendingMeshDelete = MeshCredentialDelete(
                            kind: .grokAuth, label: "Grok sign-in")
                    }
                }
            }
            .confirmationDialog(
                "Delete the \(pendingMeshDelete?.label ?? "credential") from every device in your mesh?",
                isPresented: Binding(
                    get: { pendingMeshDelete != nil },
                    set: { if !$0 { pendingMeshDelete = nil } })
            ) {
                Button("Delete Everywhere", role: .destructive) {
                    guard let target = pendingMeshDelete else { return }
                    pendingMeshDelete = nil
                    Task {
                        await store.revokeCredentialMeshWide(target.kind)
                        keySaved = ControlAPIKeyStore.hasKey
                        codexKeySaved = CodexControlAPIKeyStore.hasKey
                        grokKeySaved = XAIControlAPIKeyStore.hasKey
                    }
                }
                Button("Cancel", role: .cancel) { pendingMeshDelete = nil }
            } message: {
                Text("Every device on your mesh drops it. "
                     + "A tombstone keeps any offline device from bringing it back; signing "
                     + "in again (or saving a new key) re-enables the provider everywhere.")
            }

            Section("Nucleic Control container") {
                LabeledContent("CPUs", value: "Auto")
                LabeledContent("Memory", value: "Auto")

                Picker("Memory management", selection: $memoryManagement) {
                    ForEach(MemoryManagementLevel.allCases, id: \.rawValue) { level in
                        Text(level.label).tag(level.rawValue)
                    }
                }

                Toggle("Agent Lifecycle Protection", isOn: $splitContainersByBackend)

                Toggle("Trace shell commands", isOn: $commandTracing)

                Toggle("Automatically update the sandbox image", isOn: $autoCheckImageUpdates)
                    .onChange(of: autoCheckImageUpdates) { store.startImageUpdateChecksIfNeeded() }
                    .help("Periodically check the registry for a newer sandbox base image (a small "
                        + "digest check, no download) and surface it in Maintenance. When on, the next "
                        + "sandbox that starts also pulls a newer image automatically instead of "
                        + "reusing the cached one — no waiting for an app update. A container already "
                        + "running keeps its current image until it's re-created.")
            }

            Section("Maintenance") {
                Button {
                    checkingUpdates = true
                    Task {
                        // Check the registry for a newer base image (cheap digest HEAD) and refresh
                        // the in-place CLIs together — one "check for updates" covers both assets.
                        async let image = store.checkForImageUpdate(userInitiated: true)
                        async let clis = store.updateControlAgentCLIs()
                        let (_, results) = await (image, clis)
                        checkingUpdates = false
                        updateResults = results
                    }
                } label: {
                    HStack(spacing: 6) {
                        if checkingUpdates { ProgressView().controlSize(.small) }
                        Text(checkingUpdates ? "Checking…" : "Check for updates")
                    }
                }
                .disabled(checkingUpdates)
                .help("Check the registry for a newer sandbox base image and update the Codex and "
                    + "Claude Code CLIs in the running container to their latest versions — instant "
                    + "access to new models. Applying a base-image update uses Force re-creation.")

                imageUpdateStatusRow

                Button {
                    reclaiming = true
                    Task {
                        await store.reclaimControlMemory()
                        reclaiming = false
                    }
                } label: {
                    HStack(spacing: 6) {
                        if reclaiming { ProgressView().controlSize(.small) }
                        Text(reclaiming ? "Reclaiming…" : "Reclaim memory now")
                    }
                }
                .disabled(reclaiming)

                Button {
                    restarting = true
                    Task {
                        await store.restartControlSandbox()
                        restarting = false
                    }
                } label: {
                    HStack(spacing: 6) {
                        if restarting { ProgressView().controlSize(.small) }
                        Text(restarting ? "Restarting…" : "Restart container")
                    }
                }
                .disabled(restarting || recreating)

                Button(role: .destructive) {
                    recreating = true
                    Task {
                        await store.recreateControlSandbox()
                        recreating = false
                    }
                } label: {
                    HStack(spacing: 6) {
                        if recreating { ProgressView().controlSize(.small) }
                        Text(recreating ? "Re-creating…" : "Force re-creation")
                    }
                }
                .disabled(recreating || restarting)
            }
        }
        .formStyle(.grouped)
        .task {
            // Refresh the base-image update status when the tab opens (cheap digest check; no-op when
            // the service is off), so the Maintenance surface reflects the registry without waiting
            // for the periodic background loop.
            await store.checkForImageUpdate()
        }
        .alert("Check for updates", isPresented: Binding(
            get: { updateResults != nil },
            set: { if !$0 { updateResults = nil } }
        ), presenting: updateResults) { _ in
            Button("OK", role: .cancel) { updateResults = nil }
        } message: { results in
            Text(Self.imageStatusLine(store.imageUpdateStatus) + Self.updateSummary(results))
        }
    }

    /// One-line base-image verdict prepended to the "Check for updates" alert.
    private static func imageStatusLine(_ status: ImageUpdateStatus) -> String {
        switch status {
        case .updateAvailable:
            return ContainerServiceSettings.autoCheckImageUpdates
                ? "Base image: a newer version is available — the next sandbox to start picks it up "
                    + "automatically, or apply it now with Update now / Force re-creation.\n\n"
                : "Base image: a newer version is available — apply it with Update now / Force re-creation.\n\n"
        case .upToDate:
            return "Base image: up to date.\n\n"
        case .notInstalled:
            return "Base image: not downloaded yet.\n\n"
        case .unknown:
            return "Base image: couldn't check (offline or registry unreachable).\n\n"
        case .idle, .checking:
            return ""
        }
    }

    /// A row reflecting the sandbox base-image asset auto-update check (`store.imageUpdateStatus`).
    /// Invites the user to apply an available update via Force re-creation; otherwise a subtle status
    /// line (or nothing before the first check / when the registry couldn't be reached).
    @ViewBuilder private var imageUpdateStatusRow: some View {
        switch store.imageUpdateStatus {
        case .updateAvailable:
            HStack(spacing: 8) {
                Label("A newer sandbox image is available", systemImage: "shippingbox")
                    .foregroundStyle(.orange)
                Spacer()
                Button("Update now") {
                    recreating = true
                    Task {
                        await store.applyImageUpdate()
                        recreating = false
                    }
                }
                .disabled(recreating || restarting)
            }
        case .checking:
            Label("Checking for image updates…", systemImage: "arrow.triangle.2.circlepath")
                .foregroundStyle(.secondary).font(.caption)
        case .upToDate:
            Label("Sandbox image is up to date", systemImage: "checkmark.circle")
                .foregroundStyle(.secondary).font(.caption)
        case .notInstalled:
            Label("Sandbox image not downloaded yet", systemImage: "arrow.down.circle")
                .foregroundStyle(.secondary).font(.caption)
        case .idle, .unknown:
            EmptyView()
        }
    }

    /// Human-readable summary of a "Check for updates" run for the confirmation alert.
    private static func updateSummary(_ results: [AgentCLIUpdateResult]) -> String {
        guard !results.isEmpty else {
            return "No running control container to update. Start a control chat (or use Force "
                + "re-creation to rebuild the base image), then try again."
        }
        return results.map { r in
            let head = r.success ? "✓ \(r.container)" : "✗ \(r.container)"
            let detail = r.detail.isEmpty ? "" : "\n\(r.detail)"
            return head + detail
        }.joined(separator: "\n\n")
    }
}

/// Everything about the chat experience: how the transcript renders, the composer
/// send key, and how completed chats are archived. The auto-archive policy syncs
/// to `AppStore` via `pushDefaults()`.
private struct ChatSettingsTab: View {
    @Environment(AppStore.self) private var store

    @AppStorage(TranscriptDisplay.showDebugKey) private var showDebugLines = false
    @AppStorage(TranscriptDisplay.showLockEventsKey) private var showLockEvents = true
    @AppStorage(SubmitKeyMode.storageKey) private var submitKeyRaw = SubmitKeyMode.modifierSends.rawValue
    @AppStorage(AutoArchivePolicy.storageKey) private var autoArchiveRaw = AutoArchivePolicy.fallback.rawValue
    @AppStorage(ArchivedWorktreeCleanupPolicy.storageKey) private var worktreeCleanupRaw = ArchivedWorktreeCleanupPolicy.fallback.rawValue
    @AppStorage(ArchivedWorktreeCleanupPolicy.deletesBranchKey) private var worktreeCleanupDeletesBranch = ArchivedWorktreeCleanupPolicy.deletesBranchFallback
    @AppStorage(SessionDataRetentionPolicy.storageKey) private var dataRetentionRaw = SessionDataRetentionPolicy.fallback.rawValue
    @AppStorage(EphemeralChatPolicy.savedByDefaultKey) private var scratchSavedByDefault = true

    private var submitMode: SubmitKeyMode { SubmitKeyMode(rawValue: submitKeyRaw) ?? .modifierSends }
    private var autoArchivePolicy: AutoArchivePolicy { AutoArchivePolicy(rawValue: autoArchiveRaw) ?? .fallback }
    private var worktreeCleanupPolicy: ArchivedWorktreeCleanupPolicy {
        ArchivedWorktreeCleanupPolicy(rawValue: worktreeCleanupRaw) ?? .fallback
    }
    private var dataRetentionPolicy: SessionDataRetentionPolicy {
        SessionDataRetentionPolicy(rawValue: dataRetentionRaw) ?? .fallback
    }
    private var hydrangeaStorageMode: HydrangeaStorageMode {
        store.hydrangeaSettings.storageMode
    }

    var body: some View {
        Form {
            Section("Transcript") {
                Toggle("Show advanced detail", isOn: $showDebugLines)

                Toggle("Show lock events", isOn: $showLockEvents)
            }

            Section("Composer") {
                Picker("Send with", selection: $submitKeyRaw) {
                    ForEach(SubmitKeyMode.allCases) { Text($0.label).tag($0.rawValue) }
                }
            }

            Section("Archiving") {
                Picker("Auto-archive completed chats", selection: $autoArchiveRaw) {
                    ForEach(AutoArchivePolicy.allCases) { Text($0.label).tag($0.rawValue) }
                }

                Picker("Delete archived chat worktrees", selection: $worktreeCleanupRaw) {
                    ForEach(ArchivedWorktreeCleanupPolicy.allCases) { Text($0.label).tag($0.rawValue) }
                }
                if worktreeCleanupPolicy != .never {
                    Text("Applies only to chats whose work is Done. A chat archived "
                        + "mid-conversation keeps its worktree; either way the branch (with any "
                        + "uncommitted work saved first) is kept, so unarchiving restores the "
                        + "chat exactly.")
                        .settingsCaption()

                    Toggle("Delete the chat's branch too", isOn: $worktreeCleanupDeletesBranch)
                    Text(worktreeCleanupDeletesBranch
                        ? "The branch is deleted with the worktree, whether or not its commits "
                            + "were merged or pushed anywhere. Work that never landed is gone for "
                            + "good, and unarchiving the chat gives you an empty worktree at the "
                            + "commit it started from."
                        : "Only the checkout is removed \u{2014} the branch stays, so unarchiving "
                            + "the chat brings its work back.")
                        .settingsCaption()
                }

                Picker("Reclaim archived chat data", selection: $dataRetentionRaw) {
                    ForEach(SessionDataRetentionPolicy.allCases) { Text($0.label).tag($0.rawValue) }
                }
                if dataRetentionPolicy != .never {
                    Text(hydrangeaStorageMode == .all
                        ? "With Hydrangea keeping All Copies on this Mac, a chat archived this long "
                            + "has its data compressed — never deleted — and unpacks instantly "
                            + "the next time you open it."
                        : "A chat archived this long is permanently deleted, along with its "
                            + "branch and transcript. Set Hydrangea to \u{201C}All Copies\u{201D} in "
                            + "Settings \u{2192} Hydrangea to compress instead of delete.")
                        .settingsCaption()
                }
            }

            Section("Scratch chats") {
                Toggle("Keep scratch chats by default", isOn: $scratchSavedByDefault)
                Text(scratchSavedByDefault
                    ? "New out-of-project (Scratch) chats are kept when you close their window; switch a chat to Ephemeral in its window to discard it on close."
                    : "New out-of-project (Scratch) chats are discarded — along with their scratch workspace — when you close their window; switch a chat to Saved in its window to keep it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { pushDefaults() }
        .onChange(of: autoArchiveRaw) { _, _ in pushDefaults() }
        .onChange(of: worktreeCleanupRaw) { _, _ in pushDefaults() }
        .onChange(of: worktreeCleanupDeletesBranch) { _, _ in pushDefaults() }
        .onChange(of: dataRetentionRaw) { _, _ in pushDefaults() }
        .onChange(of: store.hydrangeaSettings.storageMode) { _, _ in pushDefaults() }
    }

    private func pushDefaults() {
        store.autoArchiveIdleInterval = autoArchivePolicy.interval
        store.archivedWorktreeCleanupInterval = worktreeCleanupPolicy.interval
        // Never-means-never: with no cleanup timer there's nothing for the branch toggle to
        // ride on, so it resolves false rather than arming a delete the picker just disabled.
        store.archivedWorktreeCleanupDeletesBranch =
            worktreeCleanupPolicy != .never && worktreeCleanupDeletesBranch
        store.sessionDataRetentionInterval = dataRetentionPolicy.interval
        store.hydrangeaFullStorageEnabled = hydrangeaStorageMode == .all
    }
}

/// Agent defaults synced to `AppStore` via `pushDefaults()`.
private struct AgentsSettingsTab: View {
    @Environment(AppStore.self) private var store

    @AppStorage(ModelCatalog.defaultSupervisorModelKey) private var defaultSupervisorModel = ModelCatalog.fallbackSupervisorModel
    @AppStorage(ModelCatalog.defaultSupervisorEffortKey) private var defaultSupervisorEffort = ModelCatalog.fallbackSupervisorEffort
    @AppStorage(ModelCatalog.defaultOrchestraWorkerModelKey) private var defaultOrchestraWorkerModel = ModelCatalog.fallbackOrchestraWorkerModel
    @AppStorage(ModelCatalog.defaultOrchestraMaxWorkersKey) private var defaultOrchestraMaxWorkers = ModelCatalog.fallbackOrchestraMaxWorkers
    @AppStorage(ModelCatalog.defaultAutoKey) private var defaultAuto = false
    @AppStorage(ModelCatalog.intelligenceSliderEnabledKey) private var intelligenceSliderEnabled = true
    @AppStorage(ModelCatalog.contextSwitchEnabledKey) private var contextSwitchEnabled = false
    @AppStorage(ModelCatalog.projectMisrouteEnabledKey) private var projectMisrouteEnabled = true
    @AppStorage(ModelCatalog.defaultIntelligenceLevelKey) private var defaultIntelligenceLevel =
        IntelligenceLevel.fallback.rawValue
    @AppStorage(ModelCatalog.intelligencePinnedProviderKey) private var intelligencePinnedProviders = ""
    @AppStorage(CloudPurposeClassifierMode.storageKey)
    private var cloudClassifier = CloudPurposeClassifierMode.off.rawValue
    @AppStorage(StatusIndicatorVisibility.storageKey) private var statusVisibilityRaw = StatusIndicatorVisibility.everywhere.rawValue
    @AppStorage(StatusIndicatorVisibility.chatIncidentOverrideKey) private var showStatusInChatOnIncident = true
    @AppStorage(ExternalAgentIntegration.mcp.defaultsKey)
    private var externalMCPModels = ExternalAgentIntegration.mcp.defaultModelSelection
    @AppStorage(ExternalAgentIntegration.skills.defaultsKey)
    private var externalSkillsModels = ExternalAgentIntegration.skills.defaultModelSelection
    @AppStorage(ExternalAgentIntegration.plugins.defaultsKey)
    private var externalPluginModels = ExternalAgentIntegration.plugins.defaultModelSelection
    @AppStorage(AgentHookPassthrough.enabledKey) private var agentHookPassthrough = false
    @AppStorage(ACPAgent.genericExecutableDefaultsKey) private var genericACPExecutable = ""
    @AppStorage(ACPAgent.genericArgumentsDefaultsKey) private var genericACPArguments = ""
    @AppStorage(ContainerServiceSettings.gptViaClaudeEnabledKey) private var gptViaClaude = false
    @AppStorage(ContainerServiceSettings.grokViaClaudeEnabledKey) private var grokViaClaude = false
    @AppStorage(AgentContextWindowSettings.gpt6SolOneMillionEnabledKey)
    private var gpt6SolOneMillionContext = false
    @AppStorage(AgentContextWindowSettings.claudeOneMillionEnabledKey)
    private var claudeOneMillionContext = false
    @AppStorage(ConversationCompactionModel.storageKey)
    private var compactionModel = ConversationCompactionModel.haiku.rawValue

    /// Live install + auth state per provider, populated by an async probe on appearance and
    /// re-run whenever this tab comes back into view (so logging in/out elsewhere reflects).
    @State private var providers: [ProviderStatus] = []

    /// Three-state status dot: green = connected, orange = installed-but-unauthenticated, red = not
    /// installed. The middle state is the one that pairs with the "Log in" button.
    private static func backendStatusColor(_ p: ProviderStatus) -> Color {
        if p.isConnected { return .green }
        if p.installed { return .orange }
        return .red
    }

    /// The three-state label shown at the trailing edge of a backend row.
    private static func backendStatusText(_ p: ProviderStatus) -> String {
        if p.isConnected { return "Connected" }
        if p.installed { return "Unauthenticated" }
        return "Not Connected"
    }

    /// What the cloud classification choice actually means, ending in the SKU it resolves to right
    /// now — the setting is only as good as the provider behind it, and "Automatic" says nothing
    /// on its own about which of the two lanes a given Mac will use.
    private var cloudClassifierBlurb: String {
        let mode = CloudPurposeClassifierMode(rawValue: cloudClassifier) ?? .off
        guard mode != .off else {
            return "Every layer runs on this Mac: keyword matching, the bundled purpose "
                + "classifier, then Apple Intelligence. Nothing about your prompt leaves the "
                + "machine to be classified."
        }
        let resolved = mode.resolvedModel(connected: store.connectedProviders)
        let lane = resolved.map { "Currently classifying with \(ModelCatalog.displayName($0.sku))." }
            ?? "No provider for this choice is connected, so classification stays on this Mac "
                + "until you sign in to one."
        return "Keyword matching and the bundled on-device classifier still decide every prompt "
            + "they're sure of, with no wait. Anything they aren't goes to the cloud model "
            + "instead of Apple Intelligence and the small-model escalation. \(lane)"
    }

    /// Providers Nucleic can sign in for via its mediated OAuth — Claude, Codex, and Grok. Others
    /// own their own auth, so no in-app button is offered for them.
    /// The providers routing may use as the checkboxes show them: the stored selection, with an
    /// empty one ("Any connected") shown as every box checked.
    private var allowedProviders: Set<BackendID> {
        let stored = IntelligenceProviderSelection.parse(intelligencePinnedProviders)
        return stored.isEmpty ? Set(IntelligenceProviderSelection.selectable) : stored
    }

    /// One provider's checkbox. Unchecking removes it from the allowed set (never the last one);
    /// checking every box stores the empty "Any connected" form.
    private func providerAllowedBinding(_ backend: BackendID) -> Binding<Bool> {
        Binding(
            get: { allowedProviders.contains(backend) },
            set: { allowed in
                var selection = allowedProviders
                if allowed { selection.insert(backend) } else { selection.remove(backend) }
                guard !selection.isEmpty else { return }
                intelligencePinnedProviders = IntelligenceProviderSelection.format(selection)
            })
    }

    private static func canLogIn(_ backend: BackendID) -> Bool {
        switch backend {
        case .claudeCode, .codex, .codexExec, .grok, .antigravity: return true
        default: return false
        }
    }

    var body: some View {
        Form {
            Section("Intelligence") {
                Toggle("Intelligence slider", isOn: $intelligenceSliderEnabled)
                Text(
                    "Replaces the Model and Effort menus with a single slider: each prompt is "
                        + "classified by what it's for (planning, backend, frontend, a quick "
                        + "fix, …) and routed to the model and effort that fit — never an "
                        + "overpowered model for a simple task. Turn off to pick model and "
                        + "effort manually.")
                    .settingsCaption()
                Toggle("Offer context switches", isOn: $contextSwitchEnabled)
                Text(
                    "When a chat's work drifts to a different kind of task, offer to hand the "
                        + "chat over to the better-fit model.")
                    .settingsCaption()
                if !contextSwitchEnabled {
                    DisclosureGroup(
                        "Canary log (\(store.contextSwitchCanaryEvents.count) would-have-offered)")
                    {
                        if store.contextSwitchCanaryEvents.isEmpty {
                            Text(
                                "No would-have-offered events yet. Detection stays local and "
                                    + "records no prompt or reply text.")
                                .settingsCaption()
                        } else {
                            ForEach(store.contextSwitchCanaryEvents.suffix(5).reversed()) { event in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(
                                        "\(contextSwitchPurposeName(event.fromPurpose)) → "
                                            + "\(contextSwitchPurposeName(event.toPurpose)) · "
                                            + "\(ModelCatalog.displayName(event.model)) · "
                                            + ModelCatalog.effortDisplayName(event.effort))
                                        .font(.caption.weight(.medium))
                                    Text(
                                        "\(event.trigger == .draft ? "Draft" : "Turn end") · "
                                            + "\(event.confidence.uppercased()) via \(event.source): "
                                            + event.reason)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        Text(ContextSwitchCanaryLog.logFileURL.path)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                            .textSelection(.enabled)
                    }
                }
                Toggle("Catch prompts meant for another project", isOn: $projectMisrouteEnabled)
                Text(
                    "If an agent reaches for a file belonging to a different project, stop the "
                        + "chat before anything is edited and offer to restart it there with the "
                        + "same prompt.")
                    .settingsCaption()
                if intelligenceSliderEnabled {
                    Picker("Default level", selection: $defaultIntelligenceLevel) {
                        ForEach(IntelligenceLevel.allCases) { level in
                            Text(level.displayName).tag(level.rawValue)
                        }
                    }
                    LabeledContent("Providers") {
                        HStack(spacing: 12) {
                            ForEach(IntelligenceProviderSelection.selectable, id: \.self) { backend in
                                Toggle(
                                    IntelligenceProviderSelection.displayName(backend),
                                    isOn: providerAllowedBinding(backend))
                                    .toggleStyle(.checkbox)
                                    // The last allowed provider can't be unchecked: routing needs
                                    // somewhere to go.
                                    .disabled(allowedProviders == [backend])
                            }
                        }
                    }
                    .help("Which providers' models routing may use — e.g. Claude and Google but "
                        + "not OpenAI. With every box checked (\"Any connected\") routing picks "
                        + "the best lane across every provider you're signed in to. If every "
                        + "checked provider is at its usage limit, routing temporarily uses "
                        + "another one rather than failing.")
                    Text("Routing uses: \(IntelligenceProviderSelection.summary(IntelligenceProviderSelection.parse(intelligencePinnedProviders))).")
                        .settingsCaption()
                    Picker("Classify with a cloud model", selection: $cloudClassifier) {
                        ForEach(CloudPurposeClassifierMode.allCases) { mode in
                            Text(mode.label).tag(mode.rawValue)
                        }
                    }
                    .help("Which model decides what a prompt is for. Off keeps every layer on "
                        + "this Mac. Any other choice sends the first 600 characters of a "
                        + "prompt to that model — on a provider you're already signed in to — "
                        + "whenever the on-device classifier isn't confident.")
                    Text(cloudClassifierBlurb)
                        .settingsCaption()
                }
            }

            Section("New chats") {
                Toggle("Start new chats in Auto mode", isOn: $defaultAuto)
            }

            Section("Model context") {
                Toggle("1M Context for Claude", isOn: $claudeOneMillionContext)
                Text(
                    "Claude Code now compacts Fable 5.2, Opus, Sonnet and Haiku 5.5 near 400K "
                        + "tokens instead of their full 1M window, to lower usage on long "
                        + "sessions. Turn this on to compact near 1M again. Orchestra always "
                        + "uses 1M, for the supervisor and its workers, whatever this is set "
                        + "to. Takes effect on the next agent turn.")
                    .settingsCaption()
                Toggle("1M Context for GPT-6.1 Sol", isOn: $gpt6SolOneMillionContext)
                Text(
                    "Gives GPT-6.1 Sol a one-million-token context budget and compacts around "
                        + "900K, leaving headroom for the response. Applies to Codex and to GPT "
                        + "sessions running in the Claude Code harness. Takes effect on the next "
                        + "agent turn; long-context requests can use substantially more quota.")
                    .settingsCaption()
                Picker("Compaction model", selection: $compactionModel) {
                    ForEach(ConversationCompactionModel.allCases) { model in
                        Text(model.label).tag(model.rawValue)
                    }
                }
                Text(
                    "Once a chat's context window is more than half full, a Compact button "
                        + "appears beside the usage figure. It has this model summarize the "
                        + "conversation, then restarts the agent's context with the summary. "
                        + "Needs Claude (Haiku 5.5) or Codex (Luna Max) signed in; if the "
                        + "chosen one isn't, the other is used.")
                    .settingsCaption()
            }

            Section("Orchestra") {
                // Model + effort in one control: the supervisor conducts (plan, delegate,
                // synthesize), so only the long-horizon leaders are offered, each at the top
                // three efforts. The two halves persist to their own keys — see `supervisorBinding`.
                Picker("Supervisor model", selection: supervisorBinding) {
                    ForEach(ModelCatalog.supervisorChoices) { choice in
                        Text(choice.displayName).tag(choice)
                    }
                }
                .help("The model that plans the work and drives the subagents. Balanced runs at high effort; Deep at xhigh; Max at max.")
                Picker("Subagent model", selection: orchestraWorkerBinding) {
                    // Intelligent first, above the fixed SKUs it chooses among.
                    Text(ModelCatalog.intelligentWorkerDisplayName)
                        .tag(ModelCatalog.intelligentWorkerModel)
                    Divider()
                    // Providers set apart by a separator, as in the composer's model menu. The
                    // supervisor's own SKU is absent: it is reserved for the supervisor, so
                    // offering it would promise a pin the spawn routes around.
                    ForEach(
                        Array(
                            ModelCatalog.orchestraWorkerGroups(supervisor: defaultSupervisorModel)
                                .enumerated()), id: \.offset
                    ) { index, group in
                        if index > 0 { Divider() }
                        ForEach(group, id: \.self) { sku in
                            let badge = ModelCatalog.contextBadge(for: sku).map { Text(" \($0)").foregroundColor(.secondary) } ?? Text("")
                            Text("\(ModelCatalog.displayName(sku))\(badge)")
                                .tag(sku)
                        }
                    }
                }
                .help(
                    ModelCatalog.intelligentWorkerBlurb
                        + " The supervisor's own model isn't offered — it stays reserved for the "
                        + "supervisor, so a fan-out can't spend the conductor's allowance on its "
                        + "own subagents.")
                Picker("Max concurrent subagents", selection: $defaultOrchestraMaxWorkers) {
                    ForEach(ModelCatalog.orchestraMaxWorkerChoices, id: \.self) { count in
                        Text(count <= 0 ? "Unlimited" : "\(count)").tag(count)
                    }
                }
                .help("How many subagents the supervisor may run at once. Extra spawns wait for a free slot. The fan-out multiplies token usage, so raise this deliberately.")
            }

            Section("External integrations") {
                integrationModelsRow("Let agents read their native MCP config (advanced)", selection: $externalMCPModels)
                integrationModelsRow("Skills", selection: $externalSkillsModels)
                integrationModelsRow("Plugins", selection: $externalPluginModels)
                Text(
                    "This controls passthrough of each harness’s native configuration. Manage "
                        + "Nucleic user MCP servers in Settings → Connectivity → MCP Servers. Use provider-configured integrations from your agent homes. Choose one or "
                        + "more models for each category. Skills retain their existing all-model "
                        + "behavior; MCP servers and plugins are explicit opt-ins.\n"
                        + "With native MCP passthrough on for a model, the agent loads that "
                        + "configuration itself and Nucleic stops injecting the same entries, so "
                        + "they run ungated by Nucleic’s approvals: Claude sessions take their own "
                        + "~/.claude.json, project Claude config and .mcp.json servers, and Codex "
                        + "sessions take their own ~/.codex/config.toml servers. Nucleic-owned "
                        + "servers are still injected and still gated.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Run my agent hooks on this Mac for sandboxed sessions", isOn: $agentHookPassthrough)
                Text(
                    "Sandboxed Claude Code and Codex sessions report each hook event to Nucleic, "
                        + "which runs the matching command hooks from your ~/.claude/settings.json "
                        + "and ~/.codex/hooks.json here, with the same input. Each running "
                        + "session appears to its hooks as a live agent process in Nucleic, so Mac "
                        + "apps that watch agents through hooks, such as Bartender's Top Shelf, "
                        + "track sandboxed sessions. Hooks only observe: their output and decisions "
                        + "don't reach the agent, and the sandbox stops running its own copy of "
                        + "them. Takes effect from each session's next turn.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Custom ACP agent") {
                TextField("Executable", text: $genericACPExecutable, prompt: Text("acp-agent"))
                    .textFieldStyle(.roundedBorder)
                TextField("Arguments", text: $genericACPArguments, prompt: Text("acp"))
                    .textFieldStyle(.roundedBorder)
                Text("Configure any command that speaks Agent Client Protocol over stdio. Arguments are split without invoking a shell; quotes and backslash escaping are supported.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Claude Code harness") {
                Toggle("Run GPT models in the Claude Code harness", isOn: $gptViaClaude)
                Text(
                    "Runs the model via the Claude Code CLI against your OpenAI credentials for "
                        + "newly created sessions and subagents. Anthropic-only features such as "
                        + "server-side web search and prompt caching don't apply.")
                    .settingsCaption()
                Toggle("Run Grok models in the Claude Code harness", isOn: $grokViaClaude)
                Text(
                    "Runs the model via the Claude Code CLI against your xAI credentials for "
                        + "newly created sessions and subagents. Anthropic-only features such as "
                        + "server-side web search and prompt caching don't apply.")
                    .settingsCaption()
            }

            #if !(NUCLEIC_STABLE || NUCLEIC_RC || NUCLEIC_BETA || NUCLEIC_CANARY)
            // Dev-channel only (same channel switch as `RunnerSettings.isAvailable`).
            Section("Developer") {
                Toggle("Step boundaries (experimental)", isOn: Binding(
                    get: { ClaudeCodeBackend.Configuration.StepBoundarySetting.resolve() },
                    set: { UserDefaults.standard.set(
                        $0 ? "on" : "off",
                        forKey: ClaudeCodeBackend.Configuration.StepBoundarySetting.defaultsKey) }))
                Text(
                    "Emits step boundaries and lets a session move mid-turn (Claude and Codex "
                        + "app-server). Takes effect at next launch. NUCLEIC_STEP_BOUNDARIES "
                        + "overrides this setting.")
                    .settingsCaption()
            }
            #endif

            Section("Backend") {
                ForEach(providers) { provider in
                    HStack(spacing: 8) {
                        Circle()
                            .fill(Self.backendStatusColor(provider))
                            .frame(width: 8, height: 8)
                        Text(provider.name)
                        Spacer()
                        // Installed but not signed in, for a provider Nucleic can drive → a one-click
                        // browser sign-in (Claude/Codex OAuth). Re-probe after so the row updates.
                        if provider.installed, !provider.authenticated,
                           Self.canLogIn(provider.backend) {
                            Button(provider.backend == .antigravity && store.antigravityLoginInProgress
                                   ? "Signing in\u{2026}" : "Log in") {
                                Task {
                                    await store.login(forBackend: provider.backend)
                                    providers = await ProviderAvailability.probeAll()
                                }
                            }
                            .controlSize(.small)
                            .disabled(provider.backend == .antigravity && store.antigravityLoginInProgress)
                        }
                        // Antigravity signs itself in (its terms forbid Nucleic holding its token), so
                        // its sign-out is agy's own logout rather than a mesh credential delete.
                        if provider.backend == .antigravity, AntigravitySignInStore.standard.isSignedIn {
                            Button("Log out") {
                                Task {
                                    await store.logoutAntigravity()
                                    providers = await ProviderAvailability.probeAll()
                                }
                            }
                            .controlSize(.small)
                            .disabled(store.antigravityLoginInProgress)
                        }
                        Text(Self.backendStatusText(provider))
                            .foregroundStyle(.secondary)
                    }
                    .help(provider.detail)
                }
            }
            .task(id: genericACPExecutable + "|" + genericACPArguments) {
                providers = await ProviderAvailability.probeAll()
            }

            Section("Service status") {
                Picker("Show status indicator", selection: $statusVisibilityRaw) {
                    ForEach(StatusIndicatorVisibility.allCases) { Text($0.label).tag($0.rawValue) }
                }
                Toggle("Show in chat during an incident on the current model's provider", isOn: $showStatusInChatOnIncident)
                    .disabled(StatusIndicatorVisibility(rawValue: statusVisibilityRaw) == .everywhere)
                ForEach(StatusProvider.allCases) { provider in
                    Toggle("Monitor \(provider.displayName)", isOn: providerBinding(provider))
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            pushDefaults()
        }
        .onChange(of: defaultSupervisorModel) { _, _ in pushDefaults() }
        .onChange(of: defaultSupervisorEffort) { _, _ in pushDefaults() }
        .onChange(of: defaultOrchestraWorkerModel) { _, _ in pushDefaults() }
        .onChange(of: defaultOrchestraMaxWorkers) { _, _ in pushDefaults() }
        .onChange(of: defaultAuto) { _, _ in pushDefaults() }
        // Routing policy reaches paired devices through the store (a phone's rail is projected
        // from it), so these two have to push as well as persist — turning the slider off here
        // must retire the phone's rail too, not just this Mac's.
        .onChange(of: intelligenceSliderEnabled) { _, _ in pushDefaults() }
        .onChange(of: contextSwitchEnabled) { _, _ in pushDefaults() }
        .onChange(of: projectMisrouteEnabled) { _, _ in pushDefaults() }
        .onChange(of: defaultIntelligenceLevel) { _, _ in pushDefaults() }
        .onChange(of: intelligencePinnedProviders) { _, _ in pushDefaults() }
        .onChange(of: gpt6SolOneMillionContext) { _, _ in pushDefaults() }
        .onChange(of: claudeOneMillionContext) { _, _ in pushDefaults() }
    }

    @ViewBuilder
    private func integrationModelsRow(_ title: String, selection: Binding<String>) -> some View {
        HStack {
            Text(title)
            Spacer()
            Menu(scopeLabel(selection.wrappedValue)) {
                Button("All models") { selection.wrappedValue = "*" }
                Button("No models") {
                    selection.wrappedValue = ExternalAgentIntegrationSettings.encodedModels([])
                }
                Divider()
                ForEach(ModelCatalog.models, id: \.self) { model in
                    Button {
                        toggleIntegrationModel(model, selection: selection)
                    } label: {
                        if scopeContains(model, raw: selection.wrappedValue) {
                            Label(ModelCatalog.displayName(model), systemImage: "checkmark")
                        } else {
                            Text(ModelCatalog.displayName(model))
                        }
                    }
                }
            }
            .fixedSize()
        }
    }

    private func scopeContains(_ model: String, raw: String) -> Bool {
        let models = ExternalAgentIntegrationSettings.models(from: raw)
        return models.contains("*") || models.contains(model)
    }

    private func scopeLabel(_ raw: String) -> String {
        let models = ExternalAgentIntegrationSettings.models(from: raw)
        if models.contains("*") { return "All models" }
        if models.isEmpty { return "No models" }
        if models.count == 1, let model = models.first {
            return ModelCatalog.displayName(model)
        }
        return "\(models.count) models"
    }

    private func toggleIntegrationModel(_ model: String, selection: Binding<String>) {
        var models = ExternalAgentIntegrationSettings.models(from: selection.wrappedValue)
        if models.contains("*") { models = Set(ModelCatalog.models) }
        if models.contains(model) {
            models.remove(model)
        } else {
            models.insert(model)
        }
        selection.wrappedValue = models == Set(ModelCatalog.models)
            ? "*" : ExternalAgentIntegrationSettings.encodedModels(models)
    }

    /// The supervisor picker's selection, projected over the two stored halves (model + effort) so
    /// the control is one row while each half keeps its own well-named key. Reads through
    /// `supervisorChoice(model:effort:)`, so a value stored before the list was shortened resolves
    /// to a real entry instead of leaving the picker blank.
    private var supervisorBinding: Binding<ModelCatalog.SupervisorChoice> {
        Binding(
            get: {
                ModelCatalog.supervisorChoice(
                    model: defaultSupervisorModel, effort: defaultSupervisorEffort)
            },
            set: { choice in
                defaultSupervisorModel = choice.model
                defaultSupervisorEffort = choice.effort
                // Choosing a supervisor retires that SKU as a worker pin — it is about to
                // disappear from the worker menu, and the spawn would route around it anyway.
                // Move the pin to Intelligent here so the two rows never disagree.
                defaultOrchestraWorkerModel = ModelCatalog.orchestraWorkerModel(
                    stored: defaultOrchestraWorkerModel, supervisor: choice.model)
            })
    }

    /// The worker picker's selection. Reads through `orchestraWorkerModel(stored:supervisor:)` so a
    /// stored SKU that is now the supervisor's shows as Intelligent rather than as a tag with no
    /// matching row.
    private var orchestraWorkerBinding: Binding<String> {
        Binding(
            get: {
                ModelCatalog.orchestraWorkerModel(
                    stored: defaultOrchestraWorkerModel, supervisor: defaultSupervisorModel)
            },
            set: { defaultOrchestraWorkerModel = $0 })
    }

    private func pushDefaults() {
        store.defaultSupervisorModel = defaultSupervisorModel
        store.defaultSupervisorEffort = defaultSupervisorEffort
        // Normalized, so a stored pin that collides with the supervisor reaches the store as
        // Intelligent rather than as a value the spawn would have to route around.
        store.defaultOrchestraWorkerModel = ModelCatalog.orchestraWorkerModel(
            stored: defaultOrchestraWorkerModel, supervisor: defaultSupervisorModel)
        store.defaultOrchestraMaxConcurrentWorkers = defaultOrchestraMaxWorkers
        store.defaultIntelligenceLevel =
            IntelligenceLevel(rawValue: defaultIntelligenceLevel) ?? .fallback
        store.intelligenceRoutingEnabled = intelligenceSliderEnabled
        store.contextSwitchEnabled = contextSwitchEnabled
        store.projectMisrouteEnabled = projectMisrouteEnabled
        store.intelligencePinnedProviders = IntelligenceProviderSelection.parse(intelligencePinnedProviders)
        store.defaultAuto = defaultAuto
        // Context badges/windows are part of the phone-facing catalog. Refresh it immediately so
        // a paired composer and its usage meter agree with the newly selected launch policy.
        store.setSyncModelCatalog(ModelCatalog.wireCatalog(codexPro: store.isCodexPro))
        // The rail a paired phone renders is projected from exactly the values just pushed, so
        // re-resolve and fan it out now rather than waiting for the next provider/quota poll.
        store.refreshRemoteIntelligenceCatalogAfterSettingsChange()
    }

    private func contextSwitchPurposeName(_ rawValue: String) -> String {
        PromptPurpose(rawValue: rawValue)?.displayName ?? rawValue
    }

    /// Toggle binding for one provider's status monitoring: reads/writes the live store set
    /// (so the row reflects state immediately) and persists the choice for next launch.
    private func providerBinding(_ provider: StatusProvider) -> Binding<Bool> {
        Binding(
            get: { store.enabledStatusProviders.contains(provider) },
            set: { isOn in
                UserDefaults.standard.set(isOn, forKey: StatusIndicatorSettings.providerKey(provider))
                var enabled = store.enabledStatusProviders
                if isOn { enabled.insert(provider) } else { enabled.remove(provider) }
                store.setEnabledStatusProviders(enabled)
            })
    }
}

/// Usage: the subscription-limit gauges from the home dashboard, gathered into Settings so
/// they're checkable without leaving the panel. All three are the same cards the home view
/// shows: `QuotaCard` reads `AppStore.subscriptionUsage` (Claude), `CodexUsageCard` reads
/// `AppStore.codexUsage` (Codex), and `GrokUsageCard` reads `AppStore.grokUsage` (Grok), each
/// falling back to its own placeholder before data lands. Unlike the dashboard, which hides a
/// provider's card until it reports, every card shows here — this is where you come to check
/// whether a provider is reporting at all.
/// Not a `Form`: the pane shows the dashboard cards verbatim so the two views stay identical.
private struct UsageSettingsTab: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("The same account-wide subscription limits shown on the home dashboard.")
                .settingsCaption()

            QuotaCard(title: "Claude")
            CodexUsageCard()
            GrokUsageCard()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
    }
}

/// Apple Intelligence model choice (used for summaries and auto-named chats), the
/// AI tool-call summarization options that depend on it, and its live availability
/// status. Summarization preferences sync to `AppStore` via `pushDefaults()`.
private struct IntelligenceSettingsTab: View {
    @Environment(AppStore.self) private var store

    @AppStorage(IntelligenceChoice.storageKey) private var choiceRaw = IntelligenceChoice.onDevice.rawValue
    @AppStorage(TranscriptDisplay.showPurposeDiagnosticsKey)
    private var showPurposeDiagnostics = false
    @AppStorage(TranscriptDisplay.summarizeToolCallsKey) private var summarizeToolCalls = true
    @AppStorage(TranscriptDisplay.toolSummaryScopeKey) private var toolSummaryScopeRaw = ToolSummaryScope.bashOnly.rawValue

    private var choice: IntelligenceChoice { IntelligenceChoice(rawValue: choiceRaw) ?? .onDevice }
    private var toolSummaryScope: ToolSummaryScope { ToolSummaryScope(rawValue: toolSummaryScopeRaw) ?? .bashOnly }

    var body: some View {
        Form {
            Section("Model") {
                Picker("Model", selection: $choiceRaw) {
                    ForEach(IntelligenceChoice.allCases) { option in
                        // Energy Aware switches on AC vs. battery, so it's meaningless on a
                        // desktop — gray it out there (desktops have no battery to detect).
                        Text(option.label)
                            .tag(option.rawValue)
                            .disabled(option == .energyAware && !PowerSource.hasBattery)
                    }
                }
                .pickerStyle(.radioGroup)
            }

            Section("Tool call summaries") {
                Toggle("Summarize tool calls with AI", isOn: $summarizeToolCalls)
                if summarizeToolCalls {
                    Picker("AI summarizes", selection: $toolSummaryScopeRaw) {
                        Text("Shell commands only").tag(ToolSummaryScope.bashOnly.rawValue)
                        Text("All tool calls").tag(ToolSummaryScope.all.rawValue)
                    }
                }
            }

            Section("Diagnostics") {
                Toggle("Show purpose diagnostics in transcripts", isOn: $showPurposeDiagnostics)
                Text(
                    "Shows the inferred purpose and routing rationale beneath routed messages."
                )
                .settingsCaption()
            }

            Section("Status") {
                LabeledContent("On-device model", value: IntelligenceAvailability.status(for: .onDevice))
                LabeledContent("Private Cloud Compute", value: IntelligenceAvailability.status(for: .privateCloudCompute))
                if PowerSource.hasBattery {
                    LabeledContent("Energy Aware", value: IntelligenceAvailability.status(for: .energyAware))
                }
            }
            .font(.callout)
        }
        .formStyle(.grouped)
        .onAppear { pushDefaults() }
        .onChange(of: summarizeToolCalls) { _, _ in pushDefaults() }
        .onChange(of: toolSummaryScopeRaw) { _, _ in pushDefaults() }
    }

    private func pushDefaults() {
        store.summarizeToolCalls = summarizeToolCalls
        store.toolSummaryScope = toolSummaryScope
    }
}

/// The **Hydrangea ▸ Devices** pane — the machines this Mac meshes with and the work it takes
/// from them: which chats it accepts, the paired phones and sibling Macs, and the runner pool.
private struct HydrangeaDevicesSettingsTab: View {
    @Environment(AppStore.self) private var store
    // Mesh participation knobs — moved here from the Agents tab so every cloud/mesh setting
    // lives under Hydrangea.
    @AppStorage(MeshDispatchSettings.acceptsKey) private var acceptsMeshDispatch = true
    @AppStorage(MeshMessagingSettings.enabledKey) private var meshMessagingEnabled = false
    @AppStorage(RemoteStreamingSettings.optimizeKey) private var optimizeRemoteStreaming = true
    @AppStorage(TerminalSharingSettings.allowPairedDevicesKey) private var shareTerminals = true

    var body: some View {
        Form {
            Section("Remote Panels") {
                Toggle("Optimize remote streaming", isOn: $optimizeRemoteStreaming)
                Text("When watching another Mac's chat, compresses shell rows, terminal output, "
                    + "and files, and streams VM screens as H.264 that only sends what changed. "
                    + "Turn off to troubleshoot, or for per-frame JPEG sharpness on a fast network. "
                    + "Applies to panels opened after toggling.")
                    .settingsCaption()
                Toggle("Let paired devices use this Mac's terminals", isOn: $shareTerminals)
                Text("Lets your iPhone and other Macs with control access open and type into "
                    + "the terminals of this Mac's chats — the same shells its Terminal panel "
                    + "shows. Turning this off refuses terminals opened after toggling.")
                    .settingsCaption()
            }

            Section("Dispatch") {
                Toggle("Accept Hydrangea-dispatched chats", isOn: $acceptsMeshDispatch)
                Text("Lets the composer's \"Hydrangea\" destination on your other devices "
                    + "auto-route new chats here when this host is the best fit — and lets "
                    + "idle Hydrangea chats move here between turns when this host frees up.")
                    .settingsCaption()
                Toggle("Agent messaging across the mesh", isOn: $meshMessagingEnabled)
                Text("Lets agents send short messages to sessions on this Mac and your other "
                    + "meshed devices (`nucleic_send_message`). Deliveries land as visible "
                    + "user turns in the target chat. Applies to chats started after toggling.")
                    .settingsCaption()
            }
            .onChange(of: acceptsMeshDispatch) {
                // The presence card carries this flag — re-announce it mesh-wide.
                store.publishRunnerPresence()
            }

            RemoteAccessSection()

            // Which Mac stands by for this Mac's chats (B6), and the experimental implicit file
            // locks with their parked-edit list (B5 phase 4).
            StandbyMacPickerSection()
            // Live copies of other Macs' session worktrees (B9).
            SessionMirrorSettingsSection()
            ParkedEditsSettingsSection()
            WorkspaceLeaseSettingsSection()
        }
        .formStyle(.grouped)
    }
}

/// **Session mirrors** (hydrangea/docs/HYDRANGEA_SESSION_MIRRORS_B9_PLAN.md W3): the
/// `nucleic.convergence.sessionMirrors` switch, off until turned on. On, this Mac keeps a live,
/// read-only copy of each chat another Mac runs in a project this Mac holds, at the chat's own
/// worktree path here when that is free, and serves its own chats to the Macs that keep one; off,
/// those copies go. This Mac's own copies follow the switch within a second; the Macs that mirror
/// this one learn it serves mirrors from its Welcome, so they start on their next connection to
/// it. The Mesh Viewer's Mirrors section lists the copies.
private struct SessionMirrorSettingsSection: View {
    @AppStorage(AppStore.sessionMirrorsDefaultsKey) private var sessionMirrors = false

    var body: some View {
        Section("Session mirrors") {
            Toggle("Mirror other Macs' live session worktrees", isOn: $sessionMirrors)
            Text("Keep a live copy of other Macs' session worktrees for the projects this Mac holds. "
                 + "Macs that mirror its sessions start on their next connection to this Mac.")
                .settingsCaption()
        }
    }
}

/// **Shared workspaces** (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §3.3, §8.20): per workspace
/// class, whether this Mac lends it to your other devices and whether this Mac's chats may borrow
/// one from them. Both are off until turned on.
private struct WorkspaceLeaseSettingsSection: View {
    @AppStorage(WorkspaceLeaseSettings.borrowMasterKey) private var borrowingAllowed = true

    var body: some View {
        Section("Shared workspaces") {
            Toggle("Allow chats on this Mac to borrow workspaces", isOn: $borrowingAllowed)
            ForEach(WorkspaceLeaseSettings.entries) { entry in
                WorkspaceLeaseClassRow(entry: entry, borrowingAllowed: borrowingAllowed)
            }
            Text("Lend: this Mac runs commands for your other devices' chats in a workspace of "
                + "that kind, on a copy of the chat's files that is written back to the chat "
                + "when the command finishes. Borrow: when this Mac can't run a command itself "
                + "(no room for another VM, or memory is tight), it asks a device that lends "
                + "that kind. Turning Lend on applies after Nucleic restarts; turning it off "
                + "refuses new requests at once and lets the ones already running finish.")
                .settingsCaption()
        }
    }
}

private struct WorkspaceLeaseClassRow: View {
    let entry: WorkspaceLeaseSettings.Entry
    let borrowingAllowed: Bool
    @AppStorage private var lend: Bool
    @AppStorage private var borrow: Bool

    init(entry: WorkspaceLeaseSettings.Entry, borrowingAllowed: Bool) {
        self.entry = entry
        self.borrowingAllowed = borrowingAllowed
        _lend = AppStorage(wrappedValue: false, entry.serveKey)
        _borrow = AppStorage(wrappedValue: false, entry.borrowKey)
    }

    var body: some View {
        HStack {
            Text(entry.title)
            Spacer()
            Toggle("Lend", isOn: $lend)
            Toggle("Borrow", isOn: $borrow).disabled(!borrowingAllowed)
        }
        .toggleStyle(.checkbox)
    }
}

/// The **Hydrangea ▸ Diagnostics** pane — the viewers, logs, and escape hatch for when the mesh
/// is stuck or Hydrangea won't come back up on its own. The viewers sit with the reset for the
/// same reason: diagnosing a stuck mesh is exactly when you need them.
private struct HydrangeaDiagnosticsSettingsTab: View {
    @Environment(AppStore.self) private var store
    @AppStorage(MeshDebugLog.enabledKey) private var meshDebugLogging = false
    @State private var confirmReset = false
    @State private var exportingLogs = false

    var body: some View {
        Form {
            // First, so the viewer reads before the buttons — and the Reset footer below stays
            // with the section that owns Reset.
            HydrangeaNetworkActivitySection()

            Section {
                Button {
                    HydrangeaViewerWindowController.shared.open(store: store)
                } label: {
                    Label("Open Hydrangea Viewer", systemImage: "square.stack.3d.up")
                }
                Text("Shows where your Copies live — which are stored on this Mac and "
                    + "which on your other devices — with each project's durability at a glance.")
                    .font(.caption).foregroundStyle(.secondary)
                Button {
                    HydrangeaMeshViewerWindowController.shared.open(store: store)
                } label: {
                    Label("Open Hydrangea Mesh Viewer", systemImage: "waveform.path.ecg")
                }
                Text("Live mesh state, host health, and an event log of dispatch, rebalance, "
                    + "and transfer decisions — for observing Hydrangea and diagnosing issues.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Mesh debug logging", isOn: $meshDebugLogging)
                Text("Writes every mesh event — relay dials and failures, peer connects, "
                    + "dispatch and transfer decisions — to a rolling log file that survives "
                    + "relaunches, so problems can be diagnosed after the fact.")
                    .font(.caption).foregroundStyle(.secondary)
                Button {
                    exportMeshLogs(detailed: false)
                } label: {
                    if exportingLogs {
                        Label("Gathering logs…", systemImage: "square.and.arrow.up")
                    } else {
                        Label("Export Mesh Logs…", systemImage: "square.and.arrow.up")
                    }
                }
                .disabled(exportingLogs)
                Text("Saves one report with this Mac's mesh state — its relay room, transports, "
                    + "and every peer it can see — plus the event trail from this launch.")
                    .font(.caption).foregroundStyle(.secondary)
                Button {
                    exportMeshLogs(detailed: true)
                } label: {
                    Label("Export Detailed Hydrangea Logs…", systemImage: "doc.text.magnifyingglass")
                }
                .disabled(exportingLogs)
                Text("Everything in the report above plus the Hydrangea internals: managed "
                    + "sessions and their rebalance cooldowns, every dispatch candidate with the "
                    + "load the scorer ranked it on, the parked queue, in-flight transfers, and "
                    + "one extra generation of the debug trail. For filing a bug.")
                    .font(.caption).foregroundStyle(.secondary)
                Button(role: .destructive) {
                    confirmReset = true
                } label: {
                    Label("Reset Hydrangea…", systemImage: "arrow.counterclockwise")
                }
            } header: {
                Text("Diagnostics")
            } footer: {
                Text("Wipes this Mac's local mesh identity, paired devices, and relay credentials, "
                    + "then restarts Hydrangea with a fresh identity. For debugging, or when the mesh "
                    + "is stuck and nothing else fixes it. Every paired device will need to re-pair "
                    + "afterward.")
            }
            .confirmationDialog(
                "Reset Hydrangea?", isPresented: $confirmReset, titleVisibility: .visible
            ) {
                Button("Reset Hydrangea", role: .destructive) {
                    Task { await store.resetHydrangeaMeshConfig() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This forgets every paired phone and Mac, deletes this Mac's mesh identity "
                    + "and relay credentials, and restarts Hydrangea with a fresh identity. Nothing "
                    + "else on this Mac is affected. You'll need to re-pair devices afterward.")
            }
        }
        .formStyle(.grouped)
    }

    /// Gather the mesh + cloud diagnostics report (async — it fetches the relay room log
    /// and pool status) and hand it to a save panel.
    private func exportMeshLogs(detailed: Bool) {
        exportingLogs = true
        Task {
            let report = detailed
                ? await store.exportDetailedHydrangeaDiagnostics()
                : await store.exportMeshDiagnostics()
            exportingLogs = false
            let panel = NSSavePanel()
            let stamp = Date().formatted(.iso8601.year().month().day().timeSeparator(.omitted))
            panel.nameFieldStringValue = detailed
                ? "nucleic-hydrangea-detailed-\(stamp).txt"
                : "nucleic-mesh-logs-\(stamp).txt"
            panel.canCreateDirectories = true
            // `begin()`, not `runModal()`: runModal parks the main thread in a nested modal
            // run loop until the user answers — the Jul 18 hang report caught exactly this
            // panel wedging the app (docs/MAIN_THREAD_PERFORMANCE_PLAN.md guardrails).
            if await panel.begin() == .OK, let url = panel.url {
                try? report.write(to: url, atomically: true, encoding: .utf8)
            }
        }
    }
}

/// The **Hydrangea ▸ Storage** pane — what this Mac keeps of your Copies, and how often it
/// captures them.
///
/// Hydrangea keeps encrypted, content-addressed **Copies** of each project's uncommitted work
/// replicated across every machine you own, so a session survives a device dying — see
/// `docs/HYDRANGEA_SHARDING.md`. This pane reads and patches the node-owned settings document.
/// Snapshot cadence and the per-Mac disk cap are both live.
private struct HydrangeaStorageSettingsTab: View {
    @Environment(AppStore.self) private var store
    @AppStorage(SessionStorageCompressionPolicy.storageKey)
    private var compressionRaw = SessionStorageCompressionPolicy.fallback.rawValue

    private var settings: HydrangeaSettingsSnapshot { store.hydrangeaSettings }
    private var storageMode: HydrangeaStorageMode { settings.storageMode }
    private var diskCapGiB: Int { settings.diskCapGiB }
    private var snapshotSeconds: Int { settings.snapshotSeconds }

    private var compressionPolicy: SessionStorageCompressionPolicy {
        SessionStorageCompressionPolicy(rawValue: compressionRaw) ?? .fallback
    }

    var body: some View {
        Form {
            Section {
                // Hydrangea is mandatory, always-on (HYDRANGEA_SHARDING D17): no enable toggle —
                // locking and durability can't sit behind a feature flag. The knobs below tune
                // storage, cadence, and transport; the only "off" states are honest
                // inabilities (repo shape, disk cap), surfaced per project.
                LabeledContent("Hydrangea", value: "Always on")
                Text("Keeps encrypted Copies of each project's uncommitted work — the live files "
                    + "and staged changes a session hasn't committed yet — on every machine you "
                    + "own at once. If a device dies or loses its disk, any of your other devices "
                    + "can rebuild the session from its Copies.")
                    .settingsCaption()
            }

            Section("Storage on this Mac") {
                Picker("This Mac keeps", selection: Binding(
                    get: { storageMode },
                    set: { apply(HydrangeaSettingsPatch(storageMode: $0)) }
                )) {
                    Text("All Copies").tag(HydrangeaStorageMode.all)
                    Text("Optimized storage").tag(HydrangeaStorageMode.optimize)
                }
                .pickerStyle(.segmented)
                Text(storageMode.explanation)
                    .settingsCaption()

                if storageMode == .optimize {
                    Stepper(
                        "Disk budget: \(diskCapGiB) GB",
                        value: Binding(
                            get: { diskCapGiB },
                            set: { apply(HydrangeaSettingsPatch(diskCapGiB: $0)) }),
                        in: 1...512,
                        step: 1)
                    Text("The most disk Copies may use on this Mac. At the cap, Hydrangea "
                        + "stops accepting new Copies and removes only safe, unassigned project "
                        + "Copies. It never trims an assigned project’s rollback history.")
                        .settingsCaption()
                }

                if storageMode == .all {
                    Picker("Compress idle chat storage", selection: $compressionRaw) {
                        ForEach(SessionStorageCompressionPolicy.allCases) {
                            Text($0.label).tag($0.rawValue)
                        }
                    }
                    Text(compressionPolicy == .never
                        ? "Every chat keeps its full session data — transcript and agent "
                            + "state — uncompressed on disk. With hundreds of chats that can "
                            + "run to many gigabytes on an All-Copies Mac."
                        : "A chat idle longer than \(compressionPolicy.durationPhrase) has "
                            + "its session data — transcript and agent state — compressed on "
                            + "disk (roughly a tenth the size). Opening the chat, or serving "
                            + "it to your mesh, unpacks it seamlessly.")
                        .settingsCaption()
                }
            }

            Section {
                Stepper(
                    "Capture every \(snapshotSeconds) seconds",
                    value: Binding(
                        get: { snapshotSeconds },
                        set: { apply(HydrangeaSettingsPatch(snapshotSeconds: $0)) }),
                    in: HydrangeaSettings.snapshotSecondsRange,
                    step: 5)
                Text("How often a live session's uncommitted state is captured while you work "
                    + "(also always at the end of every turn). More frequent means less can be "
                    + "lost if a device dies — at most this interval — but a little more churn.")
                    .settingsCaption()
            } header: {
                Text("Snapshots")
            } footer: {
                Text("Hydrangea never copies files your project ignores via .gitignore, and its "
                    + "~\(snapshotSeconds)s snapshot window means your most recent edits may be "
                    + "re-derived by the agent rather than byte-restored. Cadence changes take "
                    + "effect immediately for the live node.")
            }
        }
        .formStyle(.grouped)
        .onAppear { pushCompressionPolicy() }
        .onChange(of: settings.storageMode) { _, _ in pushCompressionPolicy() }
        .onChange(of: compressionRaw) { _, _ in pushCompressionPolicy() }
    }

    private func apply(_ patch: HydrangeaSettingsPatch) {
        Task { _ = try? await store.applyHydrangeaSettings(patch) }
    }

    /// Resolve the storage role into the store's live knobs — the `pushDefaults()` pattern the
    /// Chats tab uses, so flipping either the role or the age takes effect without a relaunch.
    /// Unlike the persistence-only relay/paranoid policy inputs, these are live today: the
    /// role gates the idle-chat compression sweep and picks the retention
    /// sweep's compress-vs-delete branch (`AppStore.sweepExpiredSessionData`).
    private func pushCompressionPolicy() {
        store.sessionStorageCompressionInterval =
            SessionStorageCompressionPolicy.resolvedInterval(mode: storageMode)
        store.sessionRuntimePruneInterval =
            SessionStorageCompressionPolicy.runtimePruneInterval
        store.hydrangeaFullStorageEnabled = storageMode == .all
    }
}

/// The **Hydrangea ▸ Network** pane — how Copies and mesh traffic travel between your machines:
/// the relay policy for Copies, the transport this Mac's devices connect over, and the Nucleic
/// Edge services that ride the relay.
private struct HydrangeaNetworkSettingsTab: View {
    @Environment(AppStore.self) private var store

    private var relayAllowed: Binding<Bool> {
        Binding(
            get: { store.hydrangeaSettings.relayAllowed },
            set: { value in
                Task {
                    _ = try? await store.applyHydrangeaSettings(
                        HydrangeaSettingsPatch(relayAllowed: value))
                }
            })
    }

    private var paranoidMode: Binding<Bool> {
        Binding(
            get: { store.hydrangeaSettings.paranoidMode },
            set: { value in
                Task {
                    _ = try? await store.applyHydrangeaSettings(
                        HydrangeaSettingsPatch(paranoidMode: value))
                }
            })
    }

    var body: some View {
        Form {
            Section("Copies") {
                Toggle("Sync Copies over the relay", isOn: relayAllowed)
                Text("Saved as the node's relay-policy input. Copy routing does not consume this "
                    + "policy yet, so changing it does not alter current connectivity.")
                    .settingsCaption()
                Toggle("Paranoid mode (shard everything)", isOn: paranoidMode)
                Text("Saved as the future full-graph sharding policy. Current project enrollment "
                    + "and sharding behavior are unchanged.")
                    .settingsCaption()
            }

            HydrangeaConnectionSections()
        }
        .formStyle(.grouped)
    }
}

private extension View {
    /// Shared styling for the small explanatory captions beneath settings controls.
    func settingsCaption() -> some View {
        self.font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Canonical links into the public support site (`nucleic.blakeslee.xyz/support`). The full
/// how-to lives on the web, so a toggle keeps a one-line hint here and defers the detail —
/// setup steps, requirements, gotchas — to the matching article via `LearnMoreLink`.
private enum SupportURL {
    private static let base = "https://nucleic.blakeslee.xyz"
    static let home = URL(string: "\(base)/support.html")!
    static let nucleicControl = URL(string: "\(base)/support/nucleic-control.html")!
    static let sandboxes = URL(string: "\(base)/support/sandboxes.html")!
    static let virtualMachines = URL(string: "\(base)/support/virtual-machines.html")!
    static let macVMBaseImage = URL(string: "\(base)/support/macos-vm-base-image.html")!
    static let computerUse = URL(string: "\(base)/support/computer-use.html")!
}

/// A compact, caption-weight "Learn more" link to a support article. Sits directly under a
/// toggle's short hint, replacing the long inline instructions that used to clutter the UI.
private struct LearnMoreLink: View {
    private let label: String
    private let url: URL

    init(_ label: String = "Learn more", url: URL) {
        self.label = label
        self.url = url
    }

    var body: some View {
        Link(destination: url) {
            HStack(spacing: 3) {
                Text(label)
                Image(systemName: "arrow.up.right").imageScale(.small)
            }
            .font(.caption)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
