import SwiftUI
import CoreImage.CIFilterBuiltins
import NucleicLiveViews
import HydrangeaProtocol
import HydrangeaTailnet
import UIKit

/// A page pushed from Settings.
private enum SettingsDestination: Hashable {
    case meshInfo
}

struct SettingsView: View {
    @EnvironmentObject var store: RemoteStore
    /// Offline UI previews: NUCLEIC_SETTINGS_PUSH=mesh opens Settings with Mesh info pushed, so a
    /// screenshot can show Back, the title and the bars together without tapping (below the fold).
    @State private var path: [SettingsDestination] =
        ProcessInfo.processInfo.environment["NUCLEIC_SETTINGS_PUSH"] == "mesh" ? [.meshInfo] : []
    @State private var showScanner = false
    @State private var showManualPair = false
    @State private var showAddDevice = false
    @State private var showRenameDevice = false
    @State private var deviceName = IdentityStore.deviceName()
    @State private var deviceNameDraft = ""
    @AppStorage("nucleic.showRawEvents") private var showRaw = false
    @AppStorage("nucleic.showLockEvents") private var showLockEvents = true
    @AppStorage(HeartbeatSettings.shareAnonymousUsageKey) private var shareAnonymousUsage = true
    @AppStorage(RemoteStreamingSettings.optimizeKey) private var optimizeRemoteStreaming = true
    @AppStorage(AppAppearance.storageKey) private var appearanceRaw = AppAppearance.system.rawValue
    @AppStorage(AppTextSize.storageKey) private var textSizeRaw = AppTextSize.medium.rawValue
    @AppStorage(ColorVisionMode.storageKey) private var colorVisionRaw = ColorVisionMode.standard.rawValue

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                if store.demoMode {
                    Section {
                        Button(role: .destructive) { store.exitDemo() } label: {
                            Label("Leave demo", systemImage: "arrow.uturn.left")
                        }
                    } header: {
                        Text("Demo")
                    } footer: {
                        Text("")
                    }
                }

                Section {
                    Picker("Theme", selection: $appearanceRaw) {
                        ForEach(AppAppearance.allCases) { appearance in
                            Text(appearance.label).tag(appearance.rawValue)
                        }
                    }
                    Picker("Text size", selection: $textSizeRaw) {
                        ForEach(AppTextSize.allCases) { size in
                            Text(size.label).tag(size.rawValue)
                        }
                    }
                    Picker("Color vision", selection: $colorVisionRaw) {
                        ForEach(ColorVisionMode.allCases) { mode in
                            Text(mode.label).tag(mode.rawValue)
                        }
                    }
                } header: {
                    Text("Appearance")
                } footer: {
                    Text("")
                }

                Section {
                    // Mesh-wide headline — "Connected" means this phone can reach the mesh (any Mac
                    // OR cloud runner), not one specific Mac. A phone that only talks to cloud runners
                    // over the relay still reads "Connected".
                    HStack(spacing: 12) {
                        Circle()
                            .fill(store.isMeshConnected ? Color.green
                                : (store.isPaired ? Color.orange : Color.secondary.opacity(0.4)))
                            .frame(width: 10, height: 10)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(store.meshStatusHeadline).font(.body.weight(.medium))
                            Text(store.meshStatusDetail).font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Reconnect") { store.reconnect() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(!store.isPaired || store.demoMode)
                    }
                    .padding(.vertical, 2)

                    // One row per device on the mesh: a live dot, its kind, and how it's reached —
                    // the connection method (LAN / Tailnet / Relay / Direct (STUN)) for a direct link,
                    // or "via <device>" when reached by way of another mesh device.
                    ForEach(store.meshDevices) { device in
                        MeshDeviceRow(device: device)
                            .swipeActions(edge: .trailing) {
                                if device.isPairedHost {
                                    Button(role: .destructive) { store.unpair(device.id) } label: {
                                        Label("Remove", systemImage: "minus.circle")
                                    }
                                }
                            }
                    }

                    if store.isPaired {
                        // Read-only diagnostics view of the mesh — the iOS analogue of the Mac's
                        // Hydrangea Mesh Viewer.
                        NavigationLink(value: SettingsDestination.meshInfo) {
                            Label("Mesh info", systemImage: "point.3.connected.trianglepath.dotted")
                        }
                    }
                } header: {
                    Text("Connection")
                } footer: {
                    Text("“Connected” means this device can reach your mesh — any of the devices "
                         + "hosting your chats. Each device shows how it's reached: on your network "
                         + "(LAN), your tailnet, the relay, a direct link, or by way of another "
                         + "device. Swipe a Mac to remove it.")
                }

                // Remote agent sign-in (docs/REMOTE_AGENT_LOGIN.md): each connected host's
                // per-provider auth state, with Sign in where that host brokers the flow.
                AgentAccountsSection()

                Section("This device") {
                    LabeledContent("Name", value: deviceName)
                    Button("Rename device") {
                        deviceNameDraft = deviceName
                        showRenameDevice = true
                    }
                    LabeledContent("Scope", value: store.grantedScope.rawValue.capitalized)
                    LabeledContent("Key fingerprint", value: store.deviceFingerprint)
                        .font(.footnote.monospaced())
                }

                Section {
                    Toggle("Resolve over Nucleic Edge", isOn: Binding(
                        get: { store.syncedSettings.resolveApprovalsViaCloud },
                        set: { store.updateSyncedSettings(
                            SyncedSettings(resolveApprovalsViaCloud: $0)) }))
                } header: {
                    Text("Lock-screen approvals")
                } footer: {
                    Text("Send Approve/Deny from the Live Activity to your Mac through the Nucleic "
                         + "relay, so a decision lands even when this iPhone is locked or off your "
                         + "Wi-Fi. When off, the lock-screen buttons open Nucleic to approve "
                         + "locally instead. Synced with your Mac.")
                }

                Section {
                    Toggle("Show lock events", isOn: $showLockEvents)
                    Toggle("Show advanced detail", isOn: $showRaw)
                } header: {
                    Text("Transcript")
                } footer: {
                    Text("Advanced detail surfaces model thought traces, per-turn token counts, "
                         + "rate-limit notices, turn markers, and raw events. Hidden by default "
                         + "so conversations stay focused and consecutive tool calls read as one group.")
                }

                Section {
                    Toggle("Optimize remote streaming", isOn: $optimizeRemoteStreaming)
                } header: {
                    Text("Remote panels")
                } footer: {
                    Text("Compress shell output and stream VM screens as H.264 video that only "
                         + "sends what changed, adapting quality to the connection. Uses far less "
                         + "data; turn off only to troubleshoot.")
                }

                Section {
                    Toggle("Share anonymous usage", isOn: $shareAnonymousUsage)
                } header: {
                    Text("Privacy")
                } footer: {
                    Text("")
                }

                Section {
                    // Grow the mesh: ask a connected Mac to mint a join code this phone shows —
                    // scan it from a new iPhone/iPad, or copy the link to a new Mac. Only when a
                    // live Mac can mint one (the phone can't originate a join code on its own).
                    if store.canAddDeviceToMesh {
                        Button {
                            showAddDevice = true
                        } label: {
                            Label("Add a device to this mesh", systemImage: "plus.circle")
                        }
                    }
                    Button {
                        store.clearEndedPairingAttempt()
                        showScanner = true
                    } label: {
                        Label("Join a Hydrangea mesh", systemImage: "circle.dotted.and.circle")
                    }
                    Button {
                        store.clearEndedPairingAttempt()
                        showManualPair = true
                    } label: {
                        Label("Enter code manually", systemImage: "keyboard")
                    }
                    // One status row for a pairing attempt that reached its Mac (a phone that is
                    // already paired adding another): waiting on the Mac's user, or why it ended.
                    switch store.pairingAttempt {
                    case .awaitingAnswer(let macName):
                        PairingWaitingRow(hostName: macName) { store.cancelPairingAttempt() }
                    case .ended(let message):
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote).foregroundStyle(.red)
                    case nil:
                        EmptyView()
                    }
                    if store.isPaired {
                        Button(role: .destructive) { store.unpair() } label: {
                            Label("Unpair this device", systemImage: "minus.circle")
                        }
                    }
                } footer: {
                    Text("")
                }

                // Which build this is — channel, version and the git commit it came from. The app
                // used to show this as a strip across the top of every screen on non-release builds.
                Section("About") {
                    let build = BuildInfo.current
                    LabeledContent("Version", value: build.versionDescription)
                    LabeledContent("Channel", value: build.channel.displayName)
                    LabeledContent("Commit", value: build.buildLabel)
                        .font(.footnote.monospaced())
                }
            }
            // Explicitly the inset-grouped look (rounded cards on the grouped background): in the
            // open display's split detail the Form otherwise came out as flat, square-cornered rows
            // running edge to edge.
            .formStyle(.grouped)
            .navigationTitle("Settings")
            .navigationDestination(for: SettingsDestination.self) { destination in
                switch destination {
                case .meshInfo: MeshInfoView()
                }
            }
            // On the open display the rows sit in a ~640 pt column instead of pushing every label
            // ~800 pt from its value; the grouped background stays full-bleed. (A grouped Form is
            // the right control for settings — two columns of it would only put a label and its
            // value further apart — so the open display gets the narrower, centred card column that
            // iPad Settings uses, not a second column.)
            .groupedColumn(640)
            // An ended pairing attempt's message is read once: leaving Settings clears it, so it
            // is not still there the next time (the same on starting another attempt, above).
            .onDisappear { store.clearEndedPairingAttempt() }
            .sheet(isPresented: $showScanner) {
                PairingScannerView { payload in
                    showScanner = false
                    store.pair(with: payload)
                }
            }
            .sheet(isPresented: $showManualPair) {
                ManualPairingView { payload in
                    showManualPair = false
                    store.pair(with: payload)
                }
            }
            .sheet(isPresented: $showAddDevice, onDismiss: { store.cancelPairingCode() }) {
                AddDeviceView()
            }
            .alert("Rename this device", isPresented: $showRenameDevice) {
                TextField("Device name", text: $deviceNameDraft)
                Button("Cancel", role: .cancel) {}
                Button("Save") {
                    if store.renameDevice(to: deviceNameDraft) {
                        deviceName = store.deviceName
                    }
                }
                .disabled(deviceNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } message: {
                Text("This name identifies your iPhone or iPad to every Mac in the mesh.")
            }
        }
    }
}

/// Shown before pairing (UX_IOS §7): explain the flow and launch the scanner.
struct PairingIntroView: View {
    @EnvironmentObject var store: RemoteStore
    @State private var showScanner = false
    @State private var showManualPair = false

    var body: some View {
        // Scrolls (only when it must — closed landscape is far shorter than the stack) and keeps a
        // readable column on the open display. It still fills the window.
        GeometryReader { proxy in
            ScrollView {
                intro
                    .frame(maxWidth: 560)
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .sheet(isPresented: $showScanner) {
            PairingScannerView { payload in
                showScanner = false
                store.pair(with: payload)
            }
        }
        .sheet(isPresented: $showManualPair) {
            ManualPairingView { payload in
                showManualPair = false
                store.pair(with: payload)
            }
        }
    }

    private var intro: some View {
        VStack(spacing: 24) {
            Image(systemName: "qrcode.viewfinder").font(.system(size: 72)).foregroundStyle(.tint)
            Text("Join your Mac's group").font(.title2.weight(.semibold))
            Text("On your Mac, open Nucleic ▸ Settings ▸ Add device to show a QR code, then scan it here — or enter the join code beneath it manually. Scanning any Mac in the group connects you to all of them.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 32)
            Button {
                showScanner = true
            } label: {
                Label("Scan QR code", systemImage: "camera").font(.headline).padding(.horizontal)
            }
            .buttonStyle(.borderedProminent)

            // A camera-free path — the iPad's scanner can't run while the app is mirrored to an
            // external display or in some Stage Manager states; pasting the code always works.
            Button {
                showManualPair = true
            } label: {
                Label("Enter code manually", systemImage: "keyboard")
            }
            .buttonStyle(.bordered)

            // Feedback after a scan: the whole UI is still the intro until pairing completes, so
            // without this a failed or in-flight pair looks like "nothing happened."
            pairingStatus

            VStack(spacing: 6) {
                Button { store.enterDemo() } label: {
                    Label("Explore a demo — no Mac needed", systemImage: "play.circle")
                }
                .buttonStyle(.bordered)
                Text("Sample data and a simulated agent — no Mac or account required.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
            .padding(.top, 8)
        }
        .padding()
    }

    /// A status line reflecting an in-flight or failed pairing attempt. Silent in the resting
    /// `.unpaired` state (the intro copy already covers that).
    @ViewBuilder
    private var pairingStatus: some View {
        if case .awaitingAnswer(let macName) = store.pairingAttempt {
            // The Mac was reached and is waiting for its user — not "connecting" any more.
            PairingWaitingRow(hostName: macName) { store.cancelPairingAttempt() }
        } else {
            switch store.connectivity {
            case .connecting, .reconnecting:
                // A first tailnet pairing with no auth key detours through a browser login
                // that can take minutes — and this intro is the ONLY screen an unpaired phone
                // has (no Settings tab yet), so the way back to the login page must live here.
                if let loginURL = store.tailnetLoginURL {
                    VStack(spacing: 6) {
                        Label("Approve this iPhone in your browser to join your tailnet.",
                              systemImage: "person.crop.circle.badge.checkmark")
                            .font(.footnote).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center).padding(.horizontal, 32)
                        Link("Open the Tailscale login page", destination: loginURL)
                            .font(.footnote.weight(.medium))
                    }
                } else {
                    Label("Connecting to your Mac…", systemImage: "arrow.triangle.2.circlepath")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            case .hostOffline:
                Label("Can't reach your Mac. Make sure it's on the same Wi‑Fi and remote access is on.",
                      systemImage: "wifi.exclamationmark")
                    .font(.footnote).foregroundStyle(.orange)
                    .multilineTextAlignment(.center).padding(.horizontal, 32)
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote).foregroundStyle(.red)
                    .multilineTextAlignment(.center).padding(.horizontal, 32)
            case .connected, .unpaired:
                EmptyView()
            }
        }
    }
}

/// The state shown while a Mac's user is answering this iPhone's pairing request (T3 tenancy: a new
/// device is confirmed on the Mac). Shared by the pairing intro and Settings; Cancel gives up.
struct PairingWaitingRow: View {
    @EnvironmentObject var store: RemoteStore
    let hostName: String
    let onCancel: () -> Void

    /// This device's own key fingerprint in the form the Mac's pairing sheet shows: upper case, in
    /// groups of four, so the two screens can be compared by eye.
    private var groupedFingerprint: String {
        let characters = Array(store.deviceFingerprint.uppercased())
        return stride(from: 0, to: characters.count, by: 4).map { start in
            String(characters[start..<min(start + 4, characters.count)])
        }.joined(separator: " ")
    }

    var body: some View {
        VStack(spacing: 8) {
            ProgressView()
            Text("Waiting for \(hostName) to confirm this iPhone")
                .font(.footnote.weight(.medium))
                .multilineTextAlignment(.center)
            Text("Answer on your Mac, and keep this screen open.")
                .font(.footnote).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            // The Mac asks its user to compare this with what it shows for this iPhone.
            VStack(spacing: 2) {
                Text("This iPhone's key fingerprint")
                    .font(.caption).foregroundStyle(.secondary)
                Text(groupedFingerprint)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                Text("Check that your Mac shows the same one before you allow it.")
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .accessibilityElement(children: .combine)
            Button("Cancel", role: .cancel) { onCancel() }
                .buttonStyle(.bordered)
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity)
    }
}

/// A camera-free pairing path (UX_IOS §7): paste the Mac's `nucleic://pair?d=…` code instead of
/// scanning its QR. The iPad's camera can be blocked while mirrored to an external display or in
/// some Stage Manager states, where the scanner's `couldNotStart` path leaves you stuck — this
/// always works. Parses with the same `PairingPayload(qrString:)` the scanner uses.
struct ManualPairingView: View {
    let onEntered: (PairingPayload) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var error: String?
    @FocusState private var fieldFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("nucleic://pair?d=…", text: $code, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.callout.monospaced())
                        .lineLimit(2...6)
                        .focused($fieldFocused)
                        .onChange(of: code) { error = nil }
                } header: {
                    Text("Join code")
                } footer: {
                    Text("On your Mac, open Nucleic ▸ Settings ▸ Add device and copy the join link shown beneath the QR code, then paste it here.")
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(.red)
                }
                Button {
                    submit()
                } label: {
                    Label("Join", systemImage: "link").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.defaultAction)
            }
            .navigationTitle("Enter pairing code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // Labels (title + symbol) so the items can move into a vertical bar.
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Label("Cancel", systemImage: "xmark") }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        if let pasted = UIPasteboard.general.string { code = pasted }
                    } label: {
                        Label("Paste", systemImage: "doc.on.clipboard")
                    }
                    .disabled(!UIPasteboard.general.hasStrings)
                }
            }
            .onAppear { fieldFocused = true }
        }
    }

    private func submit() {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let payload = try? PairingPayload(qrString: trimmed) else {
            error = "That isn't a valid Nucleic pairing code. Copy the link beneath the QR on your Mac."
            return
        }
        onEntered(payload)
        dismiss()
    }
}

/// "Add a device to this mesh": the phone can't mint a join code itself (it runs no listener), so
/// it asks a connected Mac to open a pairing window and relays back that Mac's code — shown here as
/// a QR to scan from a new iPhone/iPad, or a copyable link to send to a new Mac. Scanning/pasting it
/// joins the new device to the whole group. Dismissing the sheet closes the Mac's pairing window
/// (`RemoteStore.cancelPairingCode`, wired to the sheet's `onDismiss`).
struct AddDeviceView: View {
    @EnvironmentObject var store: RemoteStore
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            Form {
                switch store.addDevice {
                case .idle, .requesting:
                    Section {
                        HStack {
                            ProgressView()
                            Text("Asking a Mac in your mesh for a join code…")
                                .foregroundStyle(.secondary)
                        }
                    }
                case .unavailable:
                    Section {
                        Label("Couldn't get a join code", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("This needs a Mac in your mesh that's connected right now. Make sure "
                             + "one is reachable with its meshing service on, then try again.")
                            .font(.callout).foregroundStyle(.secondary)
                        Button("Try again") { store.requestPairingCode() }
                    }
                case .ready(let code):
                    codeSection(code)
                }
            }
            .navigationTitle("Add a device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { PanelDoneToolbar() }
            // A Mac joining via this code that asks for no rights can be approved from here too:
            // the accepting Mac forwards that one question to the phone. Every other new device,
            // an iPhone or iPad included, is answered only on the Mac that made the code.
            .confirmationDialog(
                "Let “\(store.pendingMacPairRequest?.label ?? "another Mac")” join?",
                isPresented: Binding(
                    get: { store.pendingMacPairRequest != nil },
                    set: { if !$0 { store.respondMacPair(false) } }),
                titleVisibility: .visible
            ) {
                Button("Allow") { store.respondMacPair(true) }
                Button("Don't allow", role: .destructive) { store.respondMacPair(false) }
                Button("Cancel", role: .cancel) { store.respondMacPair(false) }
            } message: {
                Text("It joins the whole group — it gets the same control of your Macs' sessions an "
                     + "iPhone does, and every Mac here stays connected.")
            }
        }
        // A lone Done is not worth a vertical bar of its own.
        .singleActionSheetToolbar()
        // Fire the request as the sheet appears; `onDismiss` (on the presenter) tells the Mac to
        // close its pairing window.
        .onAppear { if case .ready = store.addDevice {} else { store.requestPairingCode() } }
        .onDisappear { copyResetTask?.cancel() }
    }

    @ViewBuilder
    private func codeSection(_ code: String) -> some View {
        Section {
            if let image = Self.qrImage(code) {
                HStack {
                    Spacer()
                    Image(uiImage: image)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 220, height: 220)
                        .padding(10)
                        .background(.white, in: RoundedRectangle(cornerRadius: 12))
                    Spacer()
                }
                .listRowBackground(Color.clear)
            }
        } header: {
            Text("Scan to join")
        } footer: {
            Text("On a new iPhone or iPad, open Nucleic Remote ▸ Join a Hydrangea mesh and scan this. "
                 + "The Mac that made this code then asks whether to add it, as a member or a "
                 + "guest, so keep that Mac within reach. A member joins the whole group — every "
                 + "Mac and device here.")
        }

        Section {
            Text(code)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Button {
                copyCode(code)
            } label: {
                Label(copied ? "Copied" : "Copy join code",
                      systemImage: copied ? "checkmark" : "doc.on.doc")
            }
        } header: {
            Text("Or send a code")
        } footer: {
            Text("Paste into “Join mesh…” on another Mac, or “Enter code manually” on an iPhone or "
                 + "iPad. Whatever joins, an iPhone or iPad included, is confirmed on the Mac that "
                 + "made this code: it asks whether to add the device, so keep that Mac within "
                 + "reach. A Mac joining can also be approved right here.")
        }
    }

    private func copyCode(_ code: String) {
        UIPasteboard.general.string = code
        withAnimation(.easeOut(duration: 0.12)) { copied = true }
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .seconds(1.4))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.2)) { copied = false }
        }
    }

    /// Render the join string as a QR code (CoreImage), mirroring the Mac's pairing sheet.
    private static func qrImage(_ string: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
