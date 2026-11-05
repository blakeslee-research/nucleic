import SwiftUI
import NucleicCore
import HydrangeaProtocol
import HydrangeaNode

/// The Mesh Viewer's **Mirrors** section (hydrangea/docs/HYDRANGEA_SESSION_MIRRORS_B9_PLAN.md W3):
/// the live, read-only copies this Mac keeps of other Macs' session worktrees and the ones it
/// serves them, each with the chat's title, its worktree, the other Mac and where it stands
/// (following, held, set down, or waiting for disk or strain), and whether the switch
/// (`nucleic.convergence.sessionMirrors`, Settings ▸ Hydrangea ▸ Devices) is on. Shown while the
/// switch is on or there is a mirror to list. Read-only; polled with the viewer's other sources
/// (`AppStore.laneMirrorReport`).
struct HydrangeaMirrorsSection: View {
    @Environment(AppStore.self) private var store
    @State private var report = HydrangeaLaneMirrorReport()
    @State private var enabled = false

    var body: some View {
        // One container, so `.task` below runs once whether or not there is anything to show.
        VStack(alignment: .leading, spacing: 6) {
            if enabled || !report.followed.isEmpty || !report.served.isEmpty {
                HStack(spacing: 8) {
                    Text("Mirrors").font(.headline)
                    Text(summary).font(.caption).foregroundStyle(.secondary)
                }
                if !report.followed.isEmpty {
                    Text("Kept here from other Macs").font(.subheadline).foregroundStyle(.secondary)
                    ForEach(report.followed) { entry in
                        MirrorRow(
                            entry: entry, title: title(entry),
                            mac: store.meshHostLabel(entry.peerDeviceID))
                    }
                }
                if !report.served.isEmpty {
                    Text("Served to other Macs").font(.subheadline).foregroundStyle(.secondary)
                    ForEach(report.served) { entry in
                        MirrorRow(
                            entry: entry, title: title(entry),
                            mac: store.meshHostLabel(entry.peerDeviceID))
                    }
                }
            }
        }
        .task {
            while !Task.isCancelled {
                report = await store.laneMirrorReport()
                enabled = store.sessionMirrorsEnabled
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// "Mirroring on · 3 following, 1 set down · serving 2". Each copy counts once, under the
    /// state its row shows: a followed mirror held back for disk or strain is waiting, not
    /// following.
    private var summary: String {
        var parts = [enabled ? "Mirroring on" : "Mirroring off"]
        let counts = report.counts
        var kept: [String] = []
        func count(_ states: Set<HydrangeaLaneMirrorReport.Entry.State>) -> Int {
            report.followed.filter { states.contains($0.state) }.count
        }
        let following = count([.following])
        let held = count([.held])
        let setDown = count([.setDown])
        let waiting = count([.waitingForDisk, .waitingForStrain])
        if following > 0 { kept.append("\(following) following") }
        if held > 0 { kept.append("\(held) held") }
        if setDown > 0 { kept.append("\(setDown) set down") }
        if waiting > 0 { kept.append("\(waiting) waiting") }
        if !kept.isEmpty { parts.append(kept.joined(separator: ", ")) }
        if counts.mirrorFollowers > 0 { parts.append("serving \(counts.mirrorFollowers)") }
        return parts.joined(separator: " · ")
    }

    /// The chat's title: another Mac's from this Mac's resuscitation ledger, this Mac's own from
    /// its rows; else its short ID.
    private func title(_ entry: HydrangeaLaneMirrorReport.Entry) -> String {
        store.resuscitationCandidates?[entry.sessionID]?.summary.title
            ?? store.summaries.first { $0.id == entry.sessionID }?.title
            ?? entry.sessionID.short
    }
}

private struct MirrorRow: View {
    let entry: HydrangeaLaneMirrorReport.Entry
    let title: String
    let mac: String

    private var served: Bool { entry.state == .serving || entry.state == .parked }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: served ? "arrow.up.circle" : "arrow.down.circle")
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(detail).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            Text(state)
                .font(.caption).foregroundStyle(tint)
                .help(help)
        }
        .font(.callout)
    }

    /// "humble-velvet-bison-cknl · from atlas · locked", or "… · not at its own path" (under the
    /// lane directory, or this Mac's Hydrangea data, when the chat's path here was taken).
    private var detail: String {
        var parts = [entry.worktree, served ? "to \(mac)" : "from \(mac)"]
        if !served, entry.state != .waitingForDisk, entry.state != .waitingForStrain {
            if !entry.atFinalPath { parts.append("not at its own path") }
            if entry.locked { parts.append("locked") }
        }
        return parts.joined(separator: " · ")
    }

    private var state: String {
        switch entry.state {
        case .following: "Following"
        case .held: "Held"
        case .setDown: "Set down"
        case .waitingForDisk: "Waiting for disk"
        case .waitingForStrain: "Waiting (Mac strained)"
        case .serving: "Serving"
        case .parked: "Parked"
        }
    }

    private var help: String {
        switch entry.state {
        case .following: "A live, read-only copy that follows the chat as it runs there"
        case .held: "Kept as it was: the other Mac serves no mirror here now, or turned it away for a while"
        case .setDown: "Every chat in this worktree finished: the copy stays, and goes when they are archived"
        case .waitingForDisk: "Not started: the disk holding it is low on space"
        case .waitingForStrain: "Not started: this Mac is in Low Power Mode, hot, or short of disk"
        case .serving: "The other Mac keeps a live copy of this chat's worktree"
        case .parked: "Held back under the mirror ceiling; it catches up as the queue drains"
        }
    }

    private var tint: Color {
        switch entry.state {
        case .following, .serving: .teal
        case .held, .parked, .waitingForDisk, .waitingForStrain: .orange
        case .setDown: .secondary
        }
    }
}
