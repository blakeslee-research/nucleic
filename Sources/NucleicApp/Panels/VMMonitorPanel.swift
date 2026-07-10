import SwiftUI
import AppKit
import NucleicCore

/// A live view of the session's VM screen — a "monitor" hung off the chat so the user can watch
/// the GUI state of the guest the virtual-machine service booted for it (what the agent is doing in it,
/// a build running, a simulator, Setup Assistant, …). Works for either guest OS: a session runs at most
/// one macOS *or* Linux VM at a time, and the monitor tracks whichever is up.
///
/// It polls the VM's current framebuffer a couple of times a second over the same screen-capture path
/// computer-use uses (the native in-guest agent's ScreenCaptureKit when present, else SSH
/// `screencapture`) and renders the latest frame scaled to fit. It is **read-only**: it shows the
/// screen, it doesn't drive it. When no VM is running for the chat — or the guest can't be captured —
/// it shows a status placeholder rather than a stale image.
struct VMMonitorPanel: View {
    let session: Session?
    /// When set, the monitor tracks this exact VM by name instead of the open chat's guest. Used by the
    /// floating guest-display windows the "Always open VM guest display" setting opens, which target a
    /// specific running VM regardless of which chat (if any) is in the foreground.
    var explicitVMName: String? = nil
    @Environment(AppStore.self) private var store

    @State private var frame: NSImage?
    @State private var status: Status = .idle
    /// The guest is running a headless `mac_vm_exec` command with no computer-use action in flight — its
    /// screen is static but it's busy. Drives the translucent "Working in the background…" overlay so a
    /// frozen-looking frame doesn't read as a hang. Only meaningful while a live frame is showing.
    @State private var workingInBackground = false
    /// In-flight white "pop" ripples, one per click. This monitor is read-only, so a click that lands on
    /// the guest screen does nothing — the pop at the cursor tells the user their input isn't reaching the
    /// VM. Each ripple self-removes when its animation finishes.
    @State private var clickPops: [ClickPop] = []
    /// The OS of the guest currently being tracked, so placeholder copy reads correctly for macOS vs.
    /// Linux. `nil` until an entry is matched (no VM running yet).
    @State private var guestOS: GuestOS?

    /// What the monitor is currently showing / waiting on. Drives the placeholder when there's no frame.
    private enum Status: Equatable {
        case idle          // no chat open, or the host can't run macOS guests at all
        case notRunning    // no VM is booted for this session
        case booting       // VM is up but has no IP / hasn't produced a frame yet
        case noSignal      // VM is running but capture came back empty (unprovisioned guest / VZ bug)
        case live          // showing a frame
    }

    /// The VM name(s) to track: an explicit target when given (floating guest-display window),
    /// otherwise the open chat's per-session guests — both the macOS (`nucleic-mac-<short>…`) and Linux
    /// (`nucleic-lin-<short>…`) siblings, since a session may run either. Empty with no open chat.
    private var candidateVMNames: [String] {
        if let explicitVMName { return [explicitVMName] }
        guard let session else { return [] }
        return [MacVMManager.vmName(for: session.id), MacVMManager.linuxVMName(for: session.id)]
    }

    var body: some View {
        ZStack {
            // A black stage, like a physical monitor: the guest screen sits letterboxed in it, and the
            // placeholder reads as an "off" display when nothing's live.
            Color.black
            if let frame {
                Image(nsImage: frame)
                    .resizable()
                    .interpolation(.medium)
                    .aspectRatio(contentMode: .fit)
                // The guest is doing headless work over SSH, so its screen sits frozen: lay a translucent
                // scrim + label over it so the still frame reads as "busy in the background", not hung.
                if workingInBackground { backgroundWorkingOverlay }
            } else {
                placeholder
            }
            // White pops at each click, layered above the frame. Purely visual (hit-testing off) so they
            // never swallow a subsequent click.
            ForEach(clickPops) { pop in
                ClickPopView(location: pop.location) { removeClickPop(pop.id) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeInOut(duration: 0.25), value: workingInBackground)
        // The monitor is look-only: a click never reaches the guest. Register taps ourselves purely to
        // flash a white pop at the cursor, telling the user their input isn't landing. Only while a live
        // frame is up — a placeholder ("no VM running") has nothing to mistake for an interactive screen.
        .contentShape(Rectangle())
        .onTapGesture(coordinateSpace: .local) { location in
            guard frame != nil else { return }
            clickPops.append(ClickPop(location: location))
        }
        // Restart polling when the open chat changes (a different chat means a different VM).
        .task(id: session?.id) { await poll() }
    }

    private func removeClickPop(_ id: UUID) {
        clickPops.removeAll { $0.id == id }
    }

    private var placeholder: some View {
        VStack(spacing: 10) {
            Image(systemName: placeholderIcon)
                .font(.system(size: 34)).foregroundStyle(.tertiary)
            Text(placeholderMessage)
                .font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if status == .booting || status == .noSignal {
                ProgressView().controlSize(.small)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// A partially-transparent layer over the live frame telling the user the guest is busy even though
    /// its screen isn't moving — shown while a `mac_vm_exec` command runs without any computer-use action
    /// driving the UI. Dims the frozen frame just enough to read as inactive without hiding it.
    private var backgroundWorkingOverlay: some View {
        ZStack {
            Color.black.opacity(0.45)
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Working in the background…")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: Capsule())
            .environment(\.colorScheme, .dark)
        }
        .transition(.opacity)
        .allowsHitTesting(false)  // read-only monitor: never intercept clicks
    }

    /// Poll the VM's state + screen while the panel is on screen. Keeps the last good frame across a
    /// single failed capture (a transient SSH hiccup shouldn't blank the monitor); only a stopped VM
    /// clears it.
    private func poll() async {
        frame = nil
        workingInBackground = false
        let candidates = candidateVMNames
        guard !candidates.isEmpty, store.macVMSupported else {
            status = .idle
            return
        }
        while !Task.isCancelled {
            let running = await store.runningMacVMs()
            // Match whichever of the session's guests (macOS or Linux) is actually up, and capture it
            // by its real name — the two never run at once for one session.
            if let entry = running.first(where: { candidates.contains($0.name) }) {
                guestOS = entry.os
                if let base64 = await store.captureMacVMScreen(name: entry.name),
                    let image = Self.decode(base64) {
                    frame = image
                    status = .live
                } else if frame == nil {
                    // No frame yet: distinguish "still booting" (no IP) from "up but not capturable".
                    status = entry.ipAddress == nil ? .booting : .noSignal
                }
                // else: keep showing the last good frame despite this capture miss.
                // Only meaningful over a live frame; recompute each tick so it tracks the agent's work.
                workingInBackground = frame != nil
                    ? await store.macVMWorkingInBackground(name: entry.name)
                    : false
            } else {
                frame = nil
                guestOS = nil
                status = .notRunning
                workingInBackground = false
            }
            // Refresh briskly while live; back off when there's nothing to show.
            try? await Task.sleep(for: .milliseconds(status == .live ? 1200 : 2000))
        }
    }

    private static func decode(_ base64: String) -> NSImage? {
        guard let data = Data(base64Encoded: base64) else { return nil }
        return NSImage(data: data)
    }

    private var placeholderIcon: String {
        switch status {
        case .idle: "display.trianglebadge.exclamationmark"
        case .notRunning: "power"
        case .booting: "hourglass"
        case .noSignal: "display.trianglebadge.exclamationmark"
        case .live: "display"
        }
    }

    private var placeholderMessage: String {
        switch status {
        case .idle:
            session == nil
                ? "Open a chat to monitor its VM."
                : "Running a VM needs Apple silicon."
        case .notRunning:
            "No VM is running for this chat. It appears here once the agent uses one."
        case .booting:
            "The VM is starting up…"
        case .noSignal:
            // Only macOS guests need the Screen Recording provisioning; Linux capture just needs the
            // guest's desktop to come up.
            guestOS == .linux
                ? "The VM is running, but its screen isn't capturable yet."
                : "The VM is running, but its screen isn't capturable. Showing the GUI needs a base "
                    + "image provisioned for computer use (Screen Recording permission)."
        case .live:
            ""
        }
    }
}

/// One click's worth of white-pop feedback on the read-only monitor, positioned in the panel's local
/// space. Identifiable so several rapid clicks each get their own independent pop.
private struct ClickPop: Identifiable {
    let id = UUID()
    let location: CGPoint
}

/// A single white "pop" that blooms outward from a click and fades — the feedback that tells the user
/// the monitor is look-only (their click didn't reach the guest). Self-drives its animation on appear
/// and calls `onFinished` once it's faded so the panel can drop it from the list.
private struct ClickPopView: View {
    let location: CGPoint
    let onFinished: () -> Void
    @State private var bloomed = false

    var body: some View {
        Circle()
            .fill(.white)
            .frame(width: 76, height: 76)
            .scaleEffect(bloomed ? 1.5 : 0.35)
            .opacity(bloomed ? 0 : 0.75)
            .blur(radius: 1.5)
            .position(location)
            .allowsHitTesting(false)  // pure feedback — never intercept the next click
            .onAppear { withAnimation(.easeOut(duration: 0.45)) { bloomed = true } }
            .task {
                // Outlive the 0.45 s animation, then ask the panel to remove this pop.
                try? await Task.sleep(for: .milliseconds(500))
                onFinished()
            }
    }
}
