import SwiftUI
import CoreImage.CIFilterBuiltins
import NucleicCore

/// Settings section to run the iPhone sync server and pair devices (UX_IOS §7, host side).
/// Toggling on starts the LAN listener; "Add iPhone" shows the pairing QR the phone scans.
struct RemoteAccessSection: View {
    @Environment(AppStore.self) private var store
    @State private var showPairing = false

    var body: some View {
        Section("iPhone remote access") {
            Toggle("Allow iPhone to monitor and approve", isOn: Binding(
                get: { store.syncRunning },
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

            Text("Code and transcripts are end-to-end encrypted (Noise). Pair over the same Wi‑Fi.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .sheet(isPresented: $showPairing, onDismiss: { Task { await store.endPairing() } }) {
            PairingQRSheet()
        }

        PushRelaySection()
    }
}

/// Settings for the out-of-band approval push (docs/PUSH_SETUP.md §4): wake a paired,
/// not-connected iPhone with a content-free APNS tickle, sent either **by this Mac**
/// (it holds the APNS `.p8` key and talks to Apple directly — no relay dependency) or via
/// the **Cloudflare relay** (the relay holds the key). All values are runtime host
/// settings read by `DirectAPNSConfig` / `PushRelayConfig` when the sync server starts
/// (env vars of the same names win, for scripted runs); the direct sender takes
/// precedence when both are configured, matching the picker. Applying a change restarts
/// remote access if it's running.
private struct PushRelaySection: View {
    @Environment(AppStore.self) private var store
    // Sender selection is implicit in what's configured (direct wins); the picker just
    // chooses which fields to show and which config to fill in.
    @AppStorage("nucleic.pushSenderUI") private var senderUI = "direct"
    // Direct-from-this-Mac (DirectAPNSConfig keys).
    @AppStorage("NUCLEIC_APNS_KEY_PATH") private var keyPath = ""
    @AppStorage("NUCLEIC_APNS_KEY_ID") private var keyID = ""
    @AppStorage("NUCLEIC_APNS_TEAM_ID") private var teamID = "L7UDTQ6F5W"
    // Relay (PushRelayConfig keys).
    @AppStorage("NUCLEIC_RELAY_URL") private var relayURL = ""
    @AppStorage("NUCLEIC_RELAY_ADMIN_SECRET") private var adminSecret = ""
    // Shared: which APNS environment the phone builds use.
    @AppStorage("NUCLEIC_APNS_ENV") private var apnsEnv = "sandbox"
    /// Snapshot of what the sync server last started with, so Apply appears only on real changes.
    @State private var applied: [String]?

    private var current: [String] { [keyPath, keyID, teamID, relayURL, adminSecret, apnsEnv] }
    private var dirty: Bool {
        guard store.syncRunning, let applied else { return false }
        return applied != current
    }
    private var configured: Bool {
        senderUI == "direct"
            ? !(keyPath.isEmpty || keyID.isEmpty || teamID.isEmpty)
            : !(relayURL.isEmpty || adminSecret.isEmpty)
    }

    var body: some View {
        Section("Approval push") {
            Picker("Send via", selection: $senderUI) {
                Text("This Mac (direct APNS)").tag("direct")
                Text("Cloud relay").tag("relay")
            }
            .onChange(of: senderUI) { _, mode in
                // The direct config wins at resolve time, so leaving it filled would
                // shadow a relay selection — clear the unselected side's required keys.
                if mode == "relay" { keyPath = ""; keyID = "" }
            }

            if senderUI == "direct" {
                HStack {
                    TextField("APNS key (.p8)", text: $keyPath, prompt: Text("~/keys/AuthKey_ABC123.p8"))
                        .autocorrectionDisabled()
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = false
                        panel.allowsMultipleSelection = false
                        if panel.runModal() == .OK, let url = panel.url { keyPath = url.path }
                    }
                }
                TextField("Key ID", text: $keyID, prompt: Text("ABC123DEF4"))
                    .autocorrectionDisabled()
                TextField("Team ID", text: $teamID)
                    .autocorrectionDisabled()
            } else {
                TextField("Relay URL", text: $relayURL, prompt: Text("https://api.nucleic.blakeslee.xyz"))
                    .autocorrectionDisabled()
                SecureField("Relay admin secret", text: $adminSecret)
            }

            Picker("APNS environment", selection: $apnsEnv) {
                Text("Sandbox (Xcode installs)").tag("sandbox")
                Text("Production (TestFlight / App Store)").tag("production")
            }
            if dirty {
                Button("Apply (restarts remote access)") {
                    Task {
                        await store.stopSyncServer()
                        await store.startSyncServer()
                        applied = current
                    }
                }
            }
            Text(footer)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear {
            applied = current
            // Reflect an existing configuration in the picker on first open.
            if keyPath.isEmpty, keyID.isEmpty, !relayURL.isEmpty { senderUI = "relay" }
        }
    }

    private var footer: String {
        if !configured {
            return senderUI == "direct"
                ? "Optional. Point at your APNS auth key and the Mac wakes paired iPhones for approvals itself — no cloud relay involved. The push still transits Apple (iOS offers no other background wake), but carries no code or approval detail."
                : "Optional. The relay holds the APNS key and wakes paired iPhones when this Mac asks. Requires the deployed relay (docs/PUSH_SETUP.md §3)."
        }
        return "Push wake is armed. The tickle carries no code or approval detail — the phone pulls the real approval over the encrypted channel."
    }
}

/// Renders the active pairing QR (`store.pairingQR`) for the phone to scan.
struct PairingQRSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 16) {
            Text("Scan with your iPhone").font(.headline)
            if let qr = store.pairingQR, let image = Self.qrImage(qr) {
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
            Text("Open Nucleic Remote on your iPhone ▸ Pair, and point it here.")
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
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
