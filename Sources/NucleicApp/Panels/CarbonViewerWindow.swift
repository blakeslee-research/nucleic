import SwiftUI
import AppKit
import NucleicCore
import NucleicProtocol

// MARK: - Shared settings vocabulary

/// How much of the mesh's Carbon data this Mac chooses to hold. The full spec models a per-device
/// disk cap and a rendezvous-hashed replica set (`docs/CARBON_SHARDING.md` §5, §7.3); at the user's
/// altitude that reduces to a single role choice — "hold everything" for a storage-rich desktop, or
/// "hold my share within a budget" for a laptop/phone.
enum CarbonStorageMode: String, CaseIterable, Identifiable {
    /// Keep a full set of the mesh's Carbon Copies on this Mac (desktop with ample storage).
    case all
    /// Keep only this Mac's assigned share, bounded by the disk budget (laptop/phone).
    case optimize

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: "All Copies"
        case .optimize: "Optimized"
        }
    }

    var explanation: String {
        switch self {
        case .all:
            "Best for a Mac with plenty of storage, like a desktop: this Mac keeps a full set of "
            + "Carbon Copies for the mesh, so it can rebuild any project's sessions on its own."
        case .optimize:
            "Best for a laptop or phone with limited storage: this Mac keeps only the Copies it's "
            + "assigned, staying within the disk budget below. Your other devices hold the rest."
        }
    }
}

/// The `nucleic.carbon.*` defaults keys (spec §12). Kept in one place so the Carbon settings pane
/// and the Carbon Viewer read the same values, and so the future data layer binds to the identical
/// keys the user has already been setting.
enum CarbonSettings {
    static let enabledKey = "nucleic.carbon.enabled"
    /// Default off until the data layer ships (spec says default on *once shipped*).
    static let enabledDefault = false

    static let storageModeKey = "nucleic.carbon.storageMode"

    static let diskCapGiBKey = "nucleic.carbon.diskCapGiB"
    static let diskCapGiBDefault = 2

    static let snapshotSecondsKey = "nucleic.carbon.snapshotSeconds"
    static let snapshotSecondsDefault = 20
    static let snapshotSecondsRange = 5...300

    static let relayAllowedKey = "nucleic.carbon.relayAllowed"
    static let relayAllowedDefault = true

    static let paranoidModeKey = "nucleic.carbon.paranoidMode"
    static let paranoidModeDefault = false
}

// MARK: - Window

/// The **Carbon Viewer** — a standalone, read-only window over the Carbon data layer, the sibling of
/// the Covalence Mesh Viewer. It shows what Carbon Copies are stored on *this* Mac and what lives on
/// your other mesh devices, with each project's durability at a glance (spec §12's "read-only:
/// per-project replica set + per-member sync lag; per-session durability chip").
///
/// The Carbon data layer itself ships in a later update (`docs/CARBON_SHARDING.md` is an
/// implementation-grade spec, not yet built), so today the viewer grounds itself in the *real* mesh
/// roster — the devices that will hold Copies — and is honest that no Copies are being maintained
/// yet. It gains live per-project/per-shard detail the moment `CarbonShardStore` lands.
@MainActor
final class CarbonViewerWindowController: NSObject, NSWindowDelegate {
    static let shared = CarbonViewerWindowController()

    private var window: NSWindow?

    private override init() { super.init() }

    /// Open (or refocus) the viewer. One window per app — reopening brings it forward.
    func open(store: AppStore) {
        if let window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let content = CarbonViewerView()
            .environment(store)
            .frame(minWidth: 520, minHeight: 440)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 620),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false)
        window.title = "Carbon Viewer"
        window.contentViewController = NSHostingController(rootView: content)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        window = nil
    }
}

// MARK: - Content

struct CarbonViewerView: View {
    @Environment(AppStore.self) private var store
    @AppStorage(CarbonSettings.enabledKey) private var carbonEnabled = CarbonSettings.enabledDefault
    @AppStorage(CarbonSettings.storageModeKey) private var storageModeRaw = CarbonStorageMode.optimize.rawValue
    @AppStorage(CarbonSettings.diskCapGiBKey) private var diskCapGiB = CarbonSettings.diskCapGiBDefault

    private var storageMode: CarbonStorageMode {
        CarbonStorageMode(rawValue: storageModeRaw) ?? .optimize
    }

    /// Other mesh members that can hold Carbon Copies — Macs and runners only, never phones
    /// (spec §2: phones are never Carbon members). This is where "stored elsewhere" will populate.
    private var copyHolders: [PeerClient.PeerPresence] {
        store.meshPeers
            .filter { $0.kind.canOwnSessions }
            .sorted { store.meshHostLabel($0.deviceID) < store.meshHostLabel($1.deviceID) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                summaryRow
                if !carbonEnabled {
                    disabledBanner
                } else {
                    scaffoldBanner
                }
                thisDeviceSection
                elsewhereSection
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Summary

    private var summaryRow: some View {
        HStack(spacing: 10) {
            chip(
                carbonEnabled ? "Carbon on" : "Carbon off",
                systemImage: "atom",
                tint: carbonEnabled ? .green : .secondary)
            chip(
                "This Mac: \(storageMode.label)",
                systemImage: storageMode == .all ? "internaldrive" : "slider.horizontal.3",
                tint: .blue)
            if storageMode == .optimize {
                chip("Budget \(diskCapGiB) GB", systemImage: "gauge.with.dots.needle.33percent", tint: .secondary)
            }
            chip(
                "\(copyHolders.count) other holder(s)",
                systemImage: "externaldrive.connected.to.line.below",
                tint: copyHolders.isEmpty ? .orange : .green)
            Spacer()
        }
    }

    private func chip(_ text: String, systemImage: String, tint: Color) -> some View {
        Label(text, systemImage: systemImage)
            .font(.caption)
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(tint.opacity(0.12), in: Capsule())
    }

    // MARK: Banners

    private var disabledBanner: some View {
        banner(
            symbol: "atom",
            tint: .secondary,
            title: "Carbon is turned off",
            message: "No Carbon Copies are being kept. Turn Carbon on in Settings ▸ Carbon to start "
                + "protecting your uncommitted work across the mesh.")
    }

    private var scaffoldBanner: some View {
        banner(
            symbol: "wrench.and.screwdriver",
            tint: .orange,
            title: "Carbon data layer not active yet",
            message: "Your storage preferences are saved and the mesh below shows where Copies will "
                + "live, but Carbon Copies aren't being maintained yet — the data layer ships in a "
                + "later update. Nothing here reflects real stored data.")
    }

    private func banner(symbol: String, tint: Color, title: String, message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.semibold))
                Text(message).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: This device

    private var thisDeviceSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Stored on this Mac").font(.headline)
            HStack(spacing: 8) {
                Circle().fill(Color.green).frame(width: 7, height: 7)
                Label {
                    Text("\(store.syncHostName) (this Mac)").fontWeight(.semibold)
                } icon: {
                    Image(systemName: "desktopcomputer")
                }
                Spacer()
                Text(storageMode.label)
                    .font(.caption)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.blue.opacity(0.12), in: Capsule())
            }
            .font(.callout)
            emptyStateRow(
                "No Carbon Copies stored on this Mac yet.",
                detail: storageMode == .all
                    ? "In All Copies mode this Mac will hold a full set for the mesh."
                    : "In Optimized mode this Mac will hold its assigned share, up to \(diskCapGiB) GB.")
        }
    }

    // MARK: Elsewhere

    private var elsewhereSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Stored on other devices").font(.headline)
            if copyHolders.isEmpty {
                emptyStateRow(
                    "No other Carbon-capable devices on your mesh.",
                    detail: "Pair another Mac or add a runner so Copies of this Mac's work have "
                        + "somewhere to live — a mesh of one can't protect your data elsewhere.")
            } else {
                ForEach(copyHolders, id: \.deviceID) { peer in
                    holderRow(peer)
                    Divider()
                }
            }
        }
    }

    private func holderRow(_ peer: PeerClient.PeerPresence) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Circle()
                    .fill(peer.connected ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 7, height: 7)
                Label {
                    Text(store.meshHostLabel(peer.deviceID))
                } icon: {
                    Image(systemName: peer.kind == .cloud ? "cloud" : "desktopcomputer")
                }
                Spacer()
                Text(peer.connected ? "online" : "offline")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .font(.callout)
            Text("No Copies reported yet.")
                .font(.caption2).foregroundStyle(.secondary)
                .padding(.leading, 15)
        }
    }

    // MARK: Helpers

    private func emptyStateRow(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.callout).foregroundStyle(.secondary)
            Text(detail).font(.caption2).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
    }
}
