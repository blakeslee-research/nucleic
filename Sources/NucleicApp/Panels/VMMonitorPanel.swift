import SwiftUI
import AppKit
import NucleicCore

/// A live view of the session's VM screen — a "monitor" hung off the chat so the user can watch
/// the GUI state of the guest the virtual-machine service booted for it (what the agent is doing in it,
/// a build running, a simulator, Setup Assistant, …). Works for either guest OS: a session runs at most
/// one macOS *or* Linux VM at a time, and the monitor tracks whichever is up.
///
/// It polls the VM's current framebuffer up to 30 times a second (and only while its window is on
/// screen), always host-side from the guest's
/// display driver (the `VZVirtualMachineView` framebuffer — virtio-gpu on Linux, the Mac paravirtual
/// display on macOS), never via in-guest `screencapture`, and renders the latest frame scaled to fit.
/// It is **read-only**: it shows the screen, it doesn't drive it. When no VM is running for the chat —
/// or the guest can't be captured — it shows a status placeholder rather than a stale image.
struct VMMonitorPanel: View {
    let session: Session?
    /// True for the copy hosted inside ``VMMonitorPiPController``'s floating window. The docked copy
    /// (false) idles its capture loop whenever that floating one is up, so the same guest is never
    /// captured twice.
    var isPictureInPicture = false
    @Environment(AppStore.self) private var store

    /// Full Glass mode (Settings → Appearance). When on, the docked monitor's black stage gives way to
    /// the detail pane's glass so the blank canvas around the letterboxed guest joins the single sheet of
    /// material the rest of the window wears, instead of reading as an opaque slab dropped into the glass.
    @AppStorage(UltraGlass.enabledKey) private var ultraGlass = false

    @State private var frame: NSImage?
    @State private var status: Status = .idle
    /// The guest is running a headless `mac_vm_exec` command with no computer-use action in flight — its
    /// screen is static but it's busy. Drives the translucent "Working in the background…" overlay so a
    /// frozen-looking frame doesn't read as a hang. Only meaningful while a live frame is showing.
    @State private var workingInBackground = false
    /// A rolling tail of the guest's recent `mac_vm_exec` output (stdout/stderr + `$ command` echoes),
    /// newest last. Shown in a console *under* the screen while ``workingInBackground`` holds, so a
    /// headless-busy guest reveals *what* it's running instead of just a frozen frame. Docked monitor
    /// only — the frameless PiP has no room for it. Cleared whenever the guest isn't working in background.
    @State private var backgroundLog: [MacVMLogLine] = []
    /// The guest is suspended (frozen in RAM) via a `mac_vm_control`/`linux_vm_control` `suspend`. Its
    /// screen is a still grabbed the instant it paused; we lay a dark "Paused" overlay over it so
    /// the frozen frame reads as deliberately stopped, not hung. Only meaningful over a live frame.
    @State private var paused = false
    /// The VM is powered on, but no agent operation currently owns it. Its live screen remains visible
    /// under a dark "Waiting" overlay so an idle guest reads as available rather than abandoned or hung.
    @State private var waiting = false
    /// In-flight white flashes, one per click. This monitor is read-only, so a click that lands on the
    /// guest screen does nothing — flashing the whole screen tells the user they're tapping on glass and
    /// their input isn't reaching the VM. Each flash self-removes when its animation finishes.
    @State private var clickFlashes: [ClickFlash] = []
    /// Whether this monitor's hosting window is actually on screen. Fed by ``WindowVisibilityReader`` from
    /// the window's occlusion state; when false (minimized, fully covered, or on another Space) ``poll()``
    /// stands its capture loop down so an unseen monitor never spends the main thread.
    @State private var windowVisible = true
    /// Target time between the *start* of consecutive live-frame captures — a 15 Hz budget. 15 fps is
    /// plenty for a live monitor thumbnail and keeps the main thread far clearer than a 30/60 Hz spin:
    /// the one main-actor step left in a capture is `cacheDisplay`, a full software render of the VM
    /// view's layer tree, so halving the cadence halves that per-second main-thread cost. The downscale +
    /// JPEG encode (surface side) and the JPEG decode (here) both run off the main actor, so ``poll()``
    /// sleeps the *remainder* of this budget after a capture and the budget actually paces the loop
    /// instead of collapsing to zero sleep under a heavy main-thread encode.
    private static let liveFrameBudget: Duration = .nanoseconds(1_000_000_000 / 15)  // 15 Hz
    /// Cadence for a live-but-static screen: a guest doing headless `mac_vm_exec` work
    /// (``workingInBackground``) isn't being screen-driven, so its framebuffer barely changes. Poll it a
    /// few times a second — enough to keep the under-screen console tail current and catch the occasional
    /// on-screen update — rather than paying a full software render per live-budget tick for a frame
    /// that's the same as the last one.
    private static let backgroundWorkingFrameInterval: Duration = .milliseconds(250)  // ~4 Hz
    /// Refresh interval for a monitor with nothing new to show — a paused guest serves a frozen still and
    /// an empty/booting stage has no moving frame, so poll them lazily rather than at the live budget.
    private static let idleFrameInterval: Duration = .milliseconds(2000)
    /// How often a monitor whose window is off screen re-checks whether it's back on screen. It captures
    /// nothing while dormant (nobody can see it), so this is just the wake-up latency when the window
    /// returns — short enough to feel instant.
    private static let dormantPollInterval: Duration = .milliseconds(500)
    /// Preserve the console's previous useful minimum in short/wide panels; in taller panels it expands
    /// to consume all space left below the aspect-correct monitor.
    private static let backgroundConsoleMinimumHeight: CGFloat = 150

    /// What the monitor is currently showing / waiting on. Drives the placeholder when there's no frame.
    private enum Status: Equatable {
        case idle          // no chat open, or the host can't run macOS guests at all
        case notRunning    // no VM is booted for this session
        case booting       // VM is up but has no IP / hasn't produced a frame yet
        case noSignal      // VM is running but capture came back empty (unprovisioned guest / VZ bug)
        case live          // showing a frame
        case handedToPiP   // the floating PiP is showing this guest; this docked copy stopped capturing
    }

    /// The VM name(s) to track: the open chat's per-session guests — both the macOS (`nucleic-mac-<short>…`)
    /// and Linux (`nucleic-lin-<short>…`) siblings, since a session may run either. Empty with no open chat.
    private var candidateVMNames: [String] {
        guard let session else { return [] }
        return [MacVMManager.vmName(for: session.id), MacVMManager.linuxVMName(for: session.id)]
    }

    var body: some View {
        // While the guest works headless, stack a live-output console under its (static-looking) screen so
        // the user can see what it's running. Only the docked monitor splits like this — the PiP window is
        // sized to the guest's exact aspect and has nowhere to put a console.
        Group {
            if showBackgroundLog {
                GeometryReader { geometry in
                    VStack(spacing: 0) {
                        // Keep the screen at its real aspect instead of letting its black stage greedily
                        // consume the panel's vertical space. The console below then receives every point
                        // left in the panel, which is especially useful in a tall side-column monitor.
                        monitorStage
                            .frame(height: min(
                                max(
                                    0,
                                    geometry.size.height - Self.backgroundConsoleMinimumHeight
                                ),
                                geometry.size.width / monitorAspectRatio
                            ))
                        Divider()
                        backgroundLogConsole
                    }
                }
            } else {
                monitorStage
            }
        }
        .animation(.easeInOut(duration: 0.2), value: showBackgroundLog)
        // Track whether the hosting window is on screen, so `poll()` can stand down when it isn't.
        .background(WindowVisibilityReader(isVisible: $windowVisible))
        // Restart polling when the open chat changes (a different chat means a different VM).
        .task(id: session?.id) { await poll() }
    }

    /// Whether to show the under-screen background-output console: the docked monitor only, while the guest
    /// is doing headless work and has actually produced some output to show.
    private var showBackgroundLog: Bool {
        !isPictureInPicture && workingInBackground && !backgroundLog.isEmpty
    }

    /// The live framebuffer's aspect, with the VM's standard 16:10 display as the pre-frame fallback.
    private var monitorAspectRatio: CGFloat {
        guard let frame, frame.size.height > 0 else { return 16.0 / 10.0 }
        return frame.size.width / frame.size.height
    }

    /// The monitor proper — the black stage with the letterboxed guest frame, overlays, and click flashes.
    private var monitorStage: some View {
        ZStack {
            // A black stage, like a physical monitor: the guest screen sits letterboxed in it, and the
            // placeholder reads as an "off" display when nothing's live. The floating PiP omits this
            // behind a live frame so its edges are the guest image itself: the window is exactly the
            // guest's 16:10, so any sub-point gap in the aspect-fit would otherwise leak a thin black
            // outline around all four sides. Dropping the backdrop lets that hairline fall through to
            // the transparent window instead — an entirely frameless PiP.
            if !(isPictureInPicture && frame != nil) {
                // In Full Glass mode the docked stage drops to `.clear` so the detail pane's glass (painted
                // once at the root and read through the clear inner `DetailSurface` behind this panel) shows
                // through the blank canvas around the guest, letterbox bars and empty "off" stage alike. The
                // PiP stays black even here: it's a standalone transparent window with no glass behind it, so
                // clearing it would punch a hole to the desktop rather than reveal the app's material.
                if ultraGlass && !isPictureInPicture {
                    Color.clear
                } else {
                    Color.black
                }
            }
            if let frame {
                // Frame + overlays share one aspect-fitted stage so any overlay covers only the letterboxed
                // display output, not the black bars around it.
                ZStack {
                    Image(nsImage: frame)
                        .resizable()
                        .interpolation(.medium)
                    // A suspended guest shows the still it froze on; a headless-busy guest shows a live-but-
                    // static screen. Either way the frame doesn't move, so label why: "Paused" (deliberately
                    // stopped) takes precedence over "Working in the background…" (busy over SSH),
                    // which takes precedence over "Waiting" (powered on but unused).
                    if paused { pausedOverlay }
                    else if workingInBackground { backgroundWorkingOverlay }
                    else if waiting { waitingOverlay }
                }
                .aspectRatio(frame.size.width / frame.size.height, contentMode: .fit)
            } else {
                placeholder
            }
            // White flash over the whole monitor on each click, layered above the frame. Purely visual
            // (hit-testing off) so they never swallow a subsequent click.
            ForEach(clickFlashes) { flash in
                ClickFlashView { removeClickFlash(flash.id) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeInOut(duration: 0.25), value: workingInBackground)
        .animation(.easeInOut(duration: 0.25), value: paused)
        .animation(.easeInOut(duration: 0.25), value: waiting)
        // The monitor is look-only: a click never reaches the guest. Register taps ourselves purely to
        // flash the screen white, telling the user they're tapping on glass and their input isn't landing.
        // Only while a live frame is up — a placeholder ("no VM running") has nothing to mistake for an
        // interactive screen.
        .contentShape(Rectangle())
        .onTapGesture {
            guard frame != nil else { return }
            clickFlashes.append(ClickFlash())
        }
    }

    /// A compact terminal-style console under the screen, mirroring the guest's live `mac_vm_exec`
    /// output while it works headless. Dark regardless of app theme (it reads as a terminal), monospaced,
    /// stderr and the `$ command` echoes tinted apart from stdout, and auto-scrolled to the newest line.
    private var backgroundLogConsole: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "terminal")
                Text("Background output")
                Spacer()
                ProgressView().controlSize(.mini)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        // Blank lines render as a space so they still take a row (an empty `Text` collapses).
                        ForEach(backgroundLog) { line in
                            Text(line.text.isEmpty ? " " : line.text)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(logLineColor(line.kind))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(line.id)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
                // Follow the tail: whenever a new line lands, scroll it into view.
                .onChange(of: backgroundLog.last?.id) { _, id in
                    guard let id else { return }
                    withAnimation(.linear(duration: 0.08)) { proxy.scrollTo(id, anchor: .bottom) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(white: 0.09))
        .environment(\.colorScheme, .dark)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    /// Per-line color: dim white for stdout, a soft red for stderr, a cyan for the `$ command` echoes.
    private func logLineColor(_ kind: MacVMLogLine.Kind) -> Color {
        switch kind {
        case .stdout: .white.opacity(0.85)
        case .stderr: Color(red: 1.0, green: 0.6, blue: 0.55)
        case .command: Color(red: 0.55, green: 0.85, blue: 1.0)
        }
    }

    private func removeClickFlash(_ id: UUID) {
        clickFlashes.removeAll { $0.id == id }
    }

    private var placeholder: some View {
        VStack(spacing: 10) {
            Image(systemName: placeholderIcon)
                .font(.system(size: 34)).foregroundStyle(.tertiary)
            Text(placeholderMessage)
                .font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if status == .booting {
                ProgressView().controlSize(.small)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// A dark layer over the live frame telling the user the guest is busy even though its screen isn't
    /// moving — shown while a `mac_vm_exec` command runs without any computer-use action driving the UI.
    /// It deliberately matches the paused overlay so both inactive-looking monitor states read alike.
    private var backgroundWorkingOverlay: some View {
        VMMonitorStateOverlay(state: .workingInBackground)
    }

    /// The "Paused" state over a suspended guest's frozen still: a much-darker-gray, almost-black wash to
    /// mute the frame (it's stopped, not live) plus a white pause glyph and the word "Paused". The frame
    /// underneath is the screenshot captured the instant the VM was suspended.
    private var pausedOverlay: some View {
        VMMonitorStateOverlay(state: .paused)
    }

    /// A powered-on guest with no agent operation in flight. Matches the Paused treatment so both
    /// inactive states are immediately legible, while the hourglass distinguishes available-and-idle
    /// from deliberately frozen.
    private var waitingOverlay: some View {
        VMMonitorStateOverlay(state: .waiting)
    }

    /// Poll the VM's state + screen while the panel is on screen. Keeps the last good frame across a
    /// single failed capture (a transient SSH hiccup shouldn't blank the monitor); only a stopped VM
    /// clears it.
    private func poll() async {
        frame = nil
        workingInBackground = false
        backgroundLog = []
        paused = false
        waiting = false
        let candidates = candidateVMNames
        guard !candidates.isEmpty, store.macVMSupported else {
            status = .idle
            return
        }
        // A freshly-built floating PiP card starts out "warming up" rather than "no VM", so promoting a
        // fan card (which rebuilds this view) never flashes the "No VM is running" placeholder before its
        // first capture lands. The docked monitor keeps its existing idle behavior.
        if isPictureInPicture { status = .booting }
        // Consecutive ticks where the guest wasn't in the running list. One miss on a PiP card is usually
        // a rebuild/role-swap race rather than a stopped VM, so it's ridden out; two in a row is real.
        var notFoundStreak = 0
        while !Task.isCancelled {
            // Stand down while the hosting window isn't on screen (minimized, fully covered, or on another
            // Space): nobody can see this monitor, so don't spend the main actor capturing for it. Keep the
            // last good frame so it's there instantly when the window returns; re-check on a short interval.
            if !windowVisible {
                try? await Task.sleep(for: Self.dormantPollInterval)
                continue
            }
            // The floating PiP is showing this same guest, and the two capture over the identical (and
            // not-free) screenshot path. Drop the frame and stand down until it retracts.
            if !isPictureInPicture, let session, VMMonitorPiPState.shared.visibleSessionID == session.id {
                frame = nil
                workingInBackground = false
                backgroundLog = []
                paused = false
                waiting = false
                status = .handedToPiP
                try? await Task.sleep(for: .milliseconds(500))
                continue
            }
            // Time the capture work so a live frame can pace to the live budget (sleep only the leftover
            // after the tick), while an idle/paused monitor just backs off a fixed interval.
            let tickStart = ContinuousClock.now
            let running = await store.runningMacVMs()
            // Match whichever of the session's guests (macOS or Linux) is actually up, and capture it
            // by its real name — the two never run at once for one session.
            if let entry = running.first(where: { candidates.contains($0.name) }) {
                notFoundStreak = 0
                if let data = await store.captureMacVMScreenData(name: entry.name),
                    let image = await Self.decode(data) {
                    frame = image
                    status = .live
                } else if frame == nil {
                    // No frame yet: distinguish "still booting" (agent not up) from "up but not
                    // capturable". Keyed on the real readiness flag, not the NAT IP — a vsock-ready
                    // guest often has no IP, and treating that as "still booting" wedged this overlay.
                    status = entry.booting ? .booting : .noSignal
                }
                // else: keep showing the last good frame despite this capture miss.
                // A suspended guest serves the still it froze on: label it "Paused" and don't ask about
                // background work (its CPU is stopped). Otherwise, over a live frame, track the agent's
                // headless SSH work. Recompute each tick so both flags follow the VM's real state.
                paused = frame != nil && entry.paused
                waiting = frame != nil && !paused
                    ? !(await store.macVMIsInUse(name: entry.name))
                    : false
                workingInBackground = frame != nil && !paused
                    ? await store.macVMWorkingInBackground(name: entry.name)
                    : false
                // Feed the under-screen console while (and only while) it's working headless — the docked
                // monitor is the only copy that shows it. Assign only on a real change (by tail id + count)
                // so an unchanged tail doesn't churn the list every capture tick.
                if !isPictureInPicture && workingInBackground {
                    let latest = await store.macVMBackgroundLog(name: entry.name)
                    if latest.count != backgroundLog.count || latest.last?.id != backgroundLog.last?.id {
                        backgroundLog = latest
                    }
                } else if !backgroundLog.isEmpty {
                    backgroundLog = []
                }
            } else {
                notFoundStreak += 1
                // Hold the last frame through a single miss on a PiP card (a rebuild/role-swap race);
                // a docked monitor, or a second miss in a row, blanks to "No VM" as before.
                if notFoundStreak >= 2 || !isPictureInPicture {
                    frame = nil
                    status = .notRunning
                    workingInBackground = false
                    backgroundLog = []
                    paused = false
                    waiting = false
                }
            }
            // A live, moving frame paces to the live budget: sleep only the slice of the frame the tick
            // didn't already eat (a slow encode leaves none, so it just runs as fast as it can). A guest
            // working headless has a static screen, so poll it on the slower background cadence rather
            // than software-rendering an unchanging frame at the live rate. Anything with nothing new to
            // show — a paused guest's frozen still, an empty/booting stage — backs off the idle interval.
            if status == .live && !paused && !workingInBackground {
                let remaining = Self.liveFrameBudget - (ContinuousClock.now - tickStart)
                if remaining > .zero { try? await Task.sleep(for: remaining) }
            } else if status == .live && !paused {
                try? await Task.sleep(for: Self.backgroundWorkingFrameInterval)
            } else {
                try? await Task.sleep(for: Self.idleFrameInterval)
            }
        }
    }

    /// Decode a JPEG frame into an `NSImage` **off the main actor** — a full-frame JPEG decode is far too
    /// heavy to run on the thread that also handles scrolling and keystrokes. The result is handed back
    /// across the actor boundary in an `UncheckedSendableBox` (`NSImage` isn't `Sendable`); it's freshly
    /// created and touched nowhere off-main after this, so the hand-off is safe.
    private static func decode(_ data: Data) async -> NSImage? {
        await Task.detached(priority: .userInitiated) {
            UncheckedSendableBox(value: NSImage(data: data))
        }.value.value
    }

    private var placeholderIcon: String {
        switch status {
        case .idle, .notRunning, .noSignal: "power"
        case .booting: "hourglass"
        case .live: "display"
        case .handedToPiP: "pip"
        }
    }

    private var placeholderMessage: String {
        switch status {
        case .idle, .notRunning, .noSignal:
            "No VM is running for this chat. It appears here once the agent uses one."
        case .booting:
            "The VM is starting up…"
        case .live:
            ""
        case .handedToPiP:
            "This VM is showing in the floating Picture in Picture window."
        }
    }
}

/// The presentation state laid over a VM framebuffer. Shared by the live monitor and the PiP deck's
/// lazily refreshed fan cards so an inactive card communicates the same state when it is promoted.
enum VMMonitorOverlayState: Equatable {
    case paused
    case workingInBackground
    case waiting
}

/// The shared full-frame treatment for a paused, headless-busy, or idle guest. Keeping this in one view
/// prevents the optimized snapshot cards from drifting visually from the featured live monitor.
struct VMMonitorStateOverlay: View {
    let state: VMMonitorOverlayState

    var body: some View {
        ZStack {
            Color(white: 0.08).opacity(state == .waiting ? 0.62 : 0.72)
            VStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 40, weight: .semibold))
                Text(label)
                    .font(.title3.weight(.semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .environment(\.colorScheme, .dark)
        }
        .transition(.opacity)
        .allowsHitTesting(false)
    }

    private var icon: String {
        switch state {
        case .paused: "pause.circle.fill"
        case .workingInBackground: "apple.terminal.circle.fill"
        case .waiting: "hourglass.circle.fill"
        }
    }

    private var label: String {
        switch state {
        case .paused: "Paused"
        case .workingInBackground: "Working in the background…"
        case .waiting: "Waiting…"
        }
    }
}

/// One click's worth of white-flash feedback on the read-only monitor. Identifiable so several rapid
/// clicks each get their own independent flash.
private struct ClickFlash: Identifiable {
    let id = UUID()
}

/// A white flash across the whole monitor — the feedback that tells the user the monitor is look-only
/// (their click landed on glass, not on the guest). Self-drives its animation on appear and calls
/// `onFinished` once it's faded so the panel can drop it from the list.
private struct ClickFlashView: View {
    let onFinished: () -> Void
    @State private var faded = false

    var body: some View {
        Color.white
            .opacity(faded ? 0 : 0.3)
            .allowsHitTesting(false)  // pure feedback — never intercept the next click
            .onAppear { withAnimation(.easeOut(duration: 0.35)) { faded = true } }
            .task {
                // Outlive the 0.35 s animation, then ask the panel to remove this flash.
                try? await Task.sleep(for: .milliseconds(400))
                onFinished()
            }
    }
}

/// Reports whether the monitor's hosting window is actually on screen, so the capture loop can stand
/// down when nobody can see it. Reads the window's `occlusionState`: AppKit clears `.visible` when the
/// window is minimized, fully covered by other windows, or on another Space — exactly the cases where a
/// 30 Hz framebuffer capture would be pure wasted main-thread work. Works for both the docked monitor
/// (in the main window) and the PiP/fan cards (each in its own floating panel).
private struct WindowVisibilityReader: NSViewRepresentable {
    @Binding var isVisible: Bool

    func makeNSView(context: Context) -> TrackerView {
        let view = TrackerView()
        view.onChange = { visible in if isVisible != visible { isVisible = visible } }
        return view
    }

    func updateNSView(_ nsView: TrackerView, context: Context) {}

    /// Observes its own window's occlusion state and reports `.visible` changes. Re-subscribes whenever it
    /// moves to a new window (the PiP reuses one panel across sessions, but this is cheap and robust).
    final class TrackerView: NSView {
        var onChange: ((Bool) -> Void)?
        // Set/read on the main actor and once in the nonisolated `deinit` to unregister; the token is a
        // non-Sendable value the deinit must touch, so mark it `nonisolated(unsafe)` (matches the
        // observer tokens in `MacVMComputerSurface`).
        private nonisolated(unsafe) var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer); self.observer = nil }
            guard let window else { notify(true); return }  // not in a window yet: assume visible
            notify(window.occlusionState.contains(.visible))
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let w = self.window else { return }
                    self.notify(w.occlusionState.contains(.visible))
                }
            }
        }

        /// Report a visibility change off the current call stack: `viewDidMoveToWindow` can fire inside a
        /// SwiftUI update pass, and writing `@State` synchronously there trips the "modifying state during
        /// update" warning. A main-actor `Task` hop lands the write on the next turn — cheap and rare.
        private func notify(_ visible: Bool) {
            Task { @MainActor [weak self] in self?.onChange?(visible) }
        }

        deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
    }
}
