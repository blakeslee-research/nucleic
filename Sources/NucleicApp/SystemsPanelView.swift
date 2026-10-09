import SwiftUI
import NucleicCore
import HydrangeaProtocol
import HydrangeaCore

// What used to be the sidebar's separate "Systems" pane. That mode is gone: its content — terse
// Hydrangea health, the live VMs, and the materialized containers — now leads the Control tab
// (`SidebarControlPanel`), which owns the whole column when it's selected. This file keeps the
// Hydrangea half, since it's the one part with no other home; the VM and container rows live
// beside `MacVMRow` / `ResourceMeter` in ControlPanelView.swift.

extension AppStore {
    /// Every live Hydrangea member except this Mac. Session-owning peers (Macs/runners) are
    /// normally represented by the outbound dialer's `meshPeers`, while phones and iPads connect
    /// only inbound and therefore live in `inboundConnectedDeviceIDs`. A Mac can appear in both,
    /// so form a set union before counting.
    var hydrangeaConnectedPeerCount: Int {
        inboundConnectedDeviceIDs
            .union(meshPeers.filter(\.connected).map(\.deviceID))
            .count
    }
}

/// Hydrangea reported as its own facets — reach, held work, and the machines it reaches —
/// mirroring the Settings ▸ Hydrangea panes. One row per facet rather than one row for all
/// three: a Mac that can't see the mesh and a Mac holding an unprotected project are different
/// problems, and the merged row could only ever name whichever it checked first.
///
/// Reads the AppStore-owned eager cache (`systemsHydrangeaSnapshot`, refreshed by
/// `startSystemsPolling`), so it has data the instant the Control tab is selected.
struct SidebarHydrangeaSection: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette

    var body: some View {
        let snapshot = store.systemsHydrangeaSnapshot
        VStack(alignment: .leading, spacing: 2) {
            networkRow()
            storageRow(snapshot)
            devicesRow()
        }
    }

    /// Reach: whether the mesh service is up and which methods are carrying traffic. The Mesh
    /// Viewer covers the per-peer detail; this names the live transports only.
    private func networkRow() -> some View {
        let status: (text: String, detail: String, tint: Color) = {
            if !store.syncRunning {
                return store.syncStartInFlight
                    ? ("Starting", "Connecting…", palette.attention)
                    : ("Offline", "Mesh service is not running", Color.secondary)
            }
            if store.syncActiveTransports.isEmpty {
                return ("Degraded", "No connection method reachable", palette.attention)
            }
            // Sort by the enum's own order so the line is stable across refreshes — the store
            // holds a Set, whose iteration order is not.
            let transports = SyncTransportHint.allCases
                .filter(store.syncActiveTransports.contains)
                .map(\.label)
                .joined(separator: " · ")
            return ("Online", transports, palette.success)
        }()
        return SystemStatusRow(
            symbol: "network", tint: status.tint, title: "Network",
            detail: status.detail, status: status.text)
    }

    /// Held work: whether the Copies this Mac keeps are actually safe. Deliberately independent of
    /// the mesh being reachable — an unprotected project is worth surfacing on an offline Mac too.
    private func storageRow(_ snapshot: HydrangeaStoreSnapshot?) -> some View {
        let status: (text: String, detail: String, tint: Color) = {
            guard let snapshot else { return ("Loading", "Initializing…", Color.secondary) }
            if !snapshot.blocked.isEmpty {
                let count = snapshot.blocked.count
                return (
                    "Attention", "\(count) project\(count == 1 ? "" : "s") not protected",
                    palette.attention)
            }
            let missingKeys = snapshot.projects.filter(\.keyMissing).count
            if missingKeys > 0 {
                return (
                    "Attention",
                    "\(missingKeys) project key\(missingKeys == 1 ? "" : "s") missing",
                    palette.attention)
            }
            if snapshot.totalQuarantined > 0 {
                return (
                    "Attention",
                    "\(snapshot.totalQuarantined) item"
                        + "\(snapshot.totalQuarantined == 1 ? "" : "s") quarantined",
                    palette.attention)
            }
            if snapshot.projects.isEmpty {
                return ("Active", "No Copies yet", palette.attention)
            }
            let projects = snapshot.projects.count
            return (
                "Active",
                "\(projects) project\(projects == 1 ? "" : "s") · \(snapshot.totalShards) shards",
                palette.success)
        }()
        return SystemStatusRow(
            symbol: "circle.dotted.and.circle", tint: status.tint, title: "Storage",
            detail: status.detail, status: status.text)
    }

    /// The machines on the mesh: how many are paired with this Mac, and how many of them are
    /// reachable right now.
    private func devicesRow() -> some View {
        let connected = store.hydrangeaConnectedPeerCount
        let paired = store.pairedDevices.count
        let status: (text: String, detail: String, tint: Color) = {
            if connected > 0 {
                return (
                    "\(connected) online", "\(paired) paired device\(paired == 1 ? "" : "s")",
                    palette.success)
            }
            if paired == 0 {
                return ("None", "Pair a phone or Mac to mesh with", Color.secondary)
            }
            return (
                "All offline", "\(paired) paired device\(paired == 1 ? "" : "s")", Color.secondary)
        }()
        return SystemStatusRow(
            symbol: "laptopcomputer.and.iphone", tint: status.tint, title: "Devices",
            detail: status.detail, status: status.text)
    }
}

private struct SystemStatusRow: View {
    let symbol: String
    let tint: Color
    let title: String
    let detail: String
    let status: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 12)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout).lineLimit(1)
                Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(status).font(.caption2).foregroundStyle(tint)
        }
        .padding(.vertical, 5)
    }
}
