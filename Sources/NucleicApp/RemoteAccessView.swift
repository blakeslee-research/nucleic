import SwiftUI
import CoreImage.CIFilterBuiltins
import NucleicCore
import NucleicProtocol
import NucleicTailnet

/// Settings section to run the iPhone sync server and pair devices (UX_IOS §7, host side).
/// Toggling on starts the LAN listener; "Add iPhone" shows the pairing QR the phone scans.
struct RemoteAccessSection: View {
    @Environment(AppStore.self) private var store
    @State private var showPairing = false
    @AppStorage(SyncTransportSetting.setDefaultsKey) private var transportsRaw = ""

    private var tailnetEnabled: Bool {
        let parsed = SyncTransportSetting.parseEnabled(transportsRaw)
        return (parsed.isEmpty ? SyncTransportSetting.resolveEnabled() : parsed).contains(.tailnet)
    }

    /// The Canary iOS companion is gated to trusted testers, so surface that requirement — but only
    /// until an iPhone actually pairs, which itself proves the user already has trusted-tester access.
    private var isCanaryBuild: Bool {
        switch BuildInfo.current.channel {
        case .local, .canary: true          // local is dev-interchangeable with canary
        case .beta, .releaseCandidate, .release: false
        }
    }

    var body: some View {
        Section("iPhone remote access") {
            // Trusted-tester application. TestFlight builds are gated behind an approved
            // application; this opens the web form (website/trusted-tester.html → the edge Worker).
            // Hidden once a phone pairs — a paired iPhone already proves trusted-tester access.
            if store.pairedDevices.isEmpty {
                Link(destination: URL(string: "https://nucleic.blakeslee.xyz/trusted-tester.html")!) {
                    Label("Apply to be a trusted tester", systemImage: "person.badge.shield.checkmark")
                }
                Text("Want earlier builds and a say in where the iPhone app goes? Apply for trusted-tester "
                     + "access — we review your background and, if approved, add you to internal TestFlight.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Canary Macs only pair with the Canary iOS build, which is trusted-tester–gated.
            // Same rationale as above: drop the warning once a phone has paired.
            if isCanaryBuild && store.pairedDevices.isEmpty {
                Text("The Canary iOS build is required to connect, and only Trusted Testers can access it.")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // `syncStartInFlight` keeps the toggle ON through a slow tailnet start (a
            // browser login can take minutes) instead of snapping back; toggling off
            // mid-start is honored at the start's commit point.
            Toggle("Allow iPhone to monitor and approve", isOn: Binding(
                get: { store.syncRunning || store.syncStartInFlight },
                set: { on in Task { on ? await store.startSyncServer() : await store.stopSyncServer() } }
            ))

            if store.syncRunning {
                Button {
                    showPairing = true
                    Task { await store.beginPairing() }
                } label: {
                    Label("Add iPhone…", systemImage: "qrcode")
                }

                if store.pairedDevices.isEmpty {
                    Text("No paired devices yet.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(store.pairedDevices, id: \.deviceID) { device in
                        HStack {
                            Label(device.label, systemImage: "iphone")
                            Spacer()
                            Button("Revoke") { Task { await store.revokeDevice(device.deviceID) } }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.red)
                        }
                        .font(.callout)
                    }
                }
            }

            Text(tailnetEnabled
                ? "Code and transcripts are end-to-end encrypted (Noise). Pair from anywhere on your tailnet."
                : "Code and transcripts are end-to-end encrypted (Noise). Pair over the same Wi‑Fi.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .sheet(isPresented: $showPairing, onDismiss: { Task { await store.endPairing() } }) {
            PairingQRSheet()
        }

        ConnectionTransportSection()

        PushRelaySection()
    }
}

/// Settings ▸ Remote ▸ Connection methods: which methods paired devices reach this Mac
/// over — a multi-select, not a picker; the sync server listens on every enabled method
/// at once and clients dial whichever they can reach. Local network is the zero-config
/// default. Tailnet runs an embedded Tailscale node (TailscaleKit) so devices connect
/// from anywhere on the user's tailnet — no relay in the path, same Noise E2EE. Nucleic
/// Private Relay (SYNC_PROTOCOL §3.2) isn't built yet, so its row is disabled. When only
/// Local network is on, a banner strongly recommends adding Tailnet or Relay — devices
/// lose each other off-network otherwise.
private struct ConnectionTransportSection: View {
    @Environment(AppStore.self) private var store
    @AppStorage(SyncTransportSetting.setDefaultsKey) private var transportsRaw = ""
    @State private var authKey: String = TailnetAuthStore.loadAuthKey() ?? ""
    @FocusState private var authKeyFocused: Bool

    /// The enabled method set; an empty stored string defers to `resolveEnabled`, which
    /// migrates the legacy single-choice picker value.
    private var enabled: Set<SyncTransportHint> {
        let parsed = SyncTransportSetting.parseEnabled(transportsRaw)
        return parsed.isEmpty ? SyncTransportSetting.resolveEnabled() : parsed
    }

    var body: some View {
        Section("Connection methods") {
            methodToggle(.lan, title: "Local network",
                caption: "Devices on the same Wi‑Fi find this Mac over Bonjour and connect directly.")

            methodToggle(.tailnet, title: "Tailnet",
                caption: "This Mac joins your Tailscale tailnet as its own device, so paired "
                    + "devices reach it from anywhere the tailnet does — nearby ones still "
                    + "prefer the local network.")
            if enabled.contains(.tailnet) {
                tailnetDetails
            }

            methodToggle(.relay, title: "Nucleic Private Relay",
                caption: "A zero-config fallback for when your devices can't reach each other. "
                    + "Coming soon — the relay only ever sees ciphertext.",
                comingSoon: true)

            if enabled == [.lan] {
                lanOnlyWarning
            }

            Text("End-to-end encrypted on every path.")
                .font(.caption).foregroundStyle(.secondary)
        }
        // First tailnet start with no auth key: the node mints a browser-login URL — take
        // the user straight there once; the button below covers re-opening.
        .onChange(of: store.tailnetLoginURL) {
            if let url = store.tailnetLoginURL { NSWorkspace.shared.open(url) }
        }
    }

    @ViewBuilder
    private func methodToggle(_ hint: SyncTransportHint, title: String, caption: String,
                              comingSoon: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle(isOn: methodBinding(hint)) {
                HStack(spacing: 6) {
                    Text(title)
                    statusDot(hint)
                }
            }
            .disabled(comingSoon || enabled == [hint])  // the last method can't be unchecked
            Text(caption)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let failure = store.syncTransportHealth[hint], enabled.contains(hint) || hint == .relay {
                Text(failure)
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Green = listener up, orange = enabled but failed to start; nothing when the sync
    /// server is off or the method is unchecked.
    @ViewBuilder
    private func statusDot(_ hint: SyncTransportHint) -> some View {
        if store.syncRunning, enabled.contains(hint) {
            Circle()
                .fill(store.syncActiveTransports.contains(hint) ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
        }
    }

    private var tailnetDetails: some View {
        Group {
            if TailnetSupport.isBuiltIn {
                // Commit on editing end, not per keystroke — a per-change save would
                // clear the valid Keychain key on the first backspace of an edit.
                SecureField("Tailscale auth key (optional)", text: $authKey, prompt: Text("tskey-auth-…"))
                    .autocorrectionDisabled()
                    .focused($authKeyFocused)
                    .onSubmit { TailnetAuthStore.saveAuthKey(authKey) }
                    .onChange(of: authKeyFocused) {
                        if !authKeyFocused { TailnetAuthStore.saveAuthKey(authKey) }
                    }
                if let status = store.tailnetStatus {
                    LabeledContent("Tailscale node", value: status)
                }
                if let loginURL = store.tailnetLoginURL {
                    Button {
                        NSWorkspace.shared.open(loginURL)
                    } label: {
                        Label("Open Tailscale login page", systemImage: "person.crop.circle.badge.checkmark")
                    }
                }
                Text("Leave the key empty to approve the Mac in your browser when remote "
                     + "access starts, or paste an auth key from the Tailscale admin console "
                     + "(kept in the Keychain, used once to register).")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("This build doesn't include Tailscale support — run scripts/build-tailscalekit.sh and rebuild.")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// The strong recommendation (mesh P1): LAN-only means devices lose each other the
    /// moment they leave the network. Persistent while the condition holds.
    private var lanOnlyWarning: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Local network only", systemImage: "exclamationmark.triangle.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.orange)
            Text("Your devices will lose each other the moment they leave this network. "
                 + "Add Tailnet or Nucleic Private Relay so they can always reconnect.")
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            Button("Use my Tailnet") { methodBinding(.tailnet).wrappedValue = true }
        }
        .padding(.vertical, 4)
    }

    private func methodBinding(_ hint: SyncTransportHint) -> Binding<Bool> {
        Binding(
            get: { enabled.contains(hint) },
            set: { on in
                var set = enabled
                if on { set.insert(hint) } else { set.remove(hint) }
                guard !set.isEmpty else { return }  // at least one method stays enabled
                transportsRaw = SyncTransportSetting.serializeEnabled(set)
                restartIfRunning()
            })
    }

    /// Settings are read when the sync server starts; make a method change take effect
    /// immediately by bouncing remote access when it's running (same as the Relay toggle).
    private func restartIfRunning() {
        guard store.syncRunning else { return }
        Task {
            await store.stopSyncServer()
            await store.startSyncServer()
        }
    }
}

/// The Relay section (docs/PUSH_SETUP.md §4): one toggle. Turning it on lets the Mac ask
/// the relay to wake paired iPhones for approvals when they aren't connected. There is
/// nothing to configure — the host self-enrolls with the relay for its own scoped
/// credential (Keychain-held, invisible here), the relay holds the APNS key in its Worker
/// secrets, and the push is a content-free tickle. The relay URL and APNS-environment
/// overrides surface only in local development builds; distributed builds use the
/// production relay and production APNS.
private struct PushRelaySection: View {
    @Environment(AppStore.self) private var store
    @AppStorage("nucleic.relay.enabled") private var relayEnabled = false
    // Dev-build-only overrides (env vars of the same names win, for scripted runs).
    @AppStorage("NUCLEIC_RELAY_URL") private var relayURL = ""
    @AppStorage("NUCLEIC_APNS_ENV") private var apnsEnv = "production"

    private var isDevBuild: Bool { BuildInfo.current.channel == .local }

    var body: some View {
        Section("Relay") {
            Toggle("Push notifications", isOn: $relayEnabled)
                .onChange(of: relayEnabled) { restartIfRunning() }

            if isDevBuild {
                TextField("Relay URL (dev)", text: $relayURL,
                          prompt: Text(PushRelayConfig.defaultBaseURL.absoluteString))
                    .autocorrectionDisabled()
                    .onSubmit { restartIfRunning() }
                Picker("APNS environment (dev)", selection: $apnsEnv) {
                    Text("Production (TestFlight / App Store)").tag("production")
                    Text("Sandbox (Xcode installs)").tag("sandbox")
                }
                .onChange(of: apnsEnv) { restartIfRunning() }
            }

            Text(relayEnabled
                ? "Paired iPhones get a wake notification when a chat needs approval, even when the app isn't open. The push carries no code or approval detail — the phone pulls the real approval over the encrypted channel."
                : "Off: iPhones only see approvals while connected on the local network.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Settings are read when the sync server starts; make the toggle take effect
    /// immediately by bouncing remote access when it's on.
    private func restartIfRunning() {
        guard store.syncRunning else { return }
        Task {
            await store.stopSyncServer()
            await store.startSyncServer()
        }
    }
}

/// Renders the active pairing QR (`store.pairingQR`) for the phone to scan.
struct PairingQRSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 16) {
            Text("Scan with your iPhone or iPad").font(.headline)
            if let qr = store.pairingQR {
                if let image = Self.qrImage(qr) {
                    Image(nsImage: image)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 240, height: 240)
                        .background(.white)
                        .padding(8)
                        .background(.white, in: RoundedRectangle(cornerRadius: 12))
                } else {
                    ProgressView().frame(width: 240, height: 240)
                }
                Text("Open Nucleic Remote ▸ Pair, and point it here.")
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                // Camera-free fallback: copy the pairing link and paste it into the device's
                // "Enter code manually". The iPad scanner can't run while the app is mirrored to an
                // external display or in some Stage Manager states — this always works.
                HStack(spacing: 6) {
                    Image(systemName: "keyboard").font(.caption).foregroundStyle(.secondary)
                    Text("Can't scan? Copy the code").font(.caption).foregroundStyle(.secondary)
                    CopyButton(text: qr, help: "Copy pairing code")
                }
                .padding(.top, 2)
            } else {
                ProgressView().frame(width: 240, height: 240)
            }
            Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
        }
        .padding(24)
        .frame(width: 320)
    }

    private static func qrImage(_ string: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }
}
