import SwiftUI
import NucleicCore
import HydrangeaNode

/// The Mesh Viewer's **Workspace leases** section (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §8.20):
/// the workspaces this Mac borrows from other devices and the ones it lends them, each with who
/// lends to whom, what kind, where it stands and how many of the guest's writes were parked
/// against an edit of yours. Shown only while there is something to show. Read-only, structural
/// metadata only; polled with the viewer's other sources.
struct HydrangeaLeasesSection: View {
    @Environment(AppStore.self) private var store
    @State private var model = WorkspaceLeaseViewerModel(HydrangeaLeaseDiagnostics(), label: { $0 })
    /// Root lanes this Mac follows that hold deletes and overwrites back (D4-D6 pause).
    @State private var pendingReconciles: [HydrangeaRootLanePendingReconcile] = []

    var body: some View {
        // One container, so `.task` below runs once however many rows there are.
        VStack(alignment: .leading, spacing: 6) {
            ForEach(pendingReconciles) { lane in
                Label(
                    "\(lane.count) file\(lane.count == 1 ? "" : "s") pending reconcile on "
                        + store.meshHostLabel(lane.writerDeviceID),
                    systemImage: "tray.full"
                )
                .font(.caption).foregroundStyle(.orange)
                .help("The root lane's deletes and overwrites are held, not applied, on this Mac until lane safety lands; new files still arrive")
            }
            if !model.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("Workspace leases").font(.headline)
                        Text(model.summary).font(.caption).foregroundStyle(.secondary)
                    }
                    if !model.held.isEmpty {
                        Text("Held on other devices").font(.subheadline).foregroundStyle(.secondary)
                        ForEach(model.held) { LeaseRow(row: $0) }
                    }
                    if !model.served.isEmpty {
                        Text("Lent to other devices").font(.subheadline).foregroundStyle(.secondary)
                        ForEach(model.served) { LeaseRow(row: $0) }
                    }
                }
            }
        }
        .task {
            while !Task.isCancelled {
                let diagnostics = await store.leaseDiagnostics()
                model = WorkspaceLeaseViewerModel(diagnostics, label: { store.meshHostLabel($0) })
                pendingReconciles = await store.rootLanePendingReconciles()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

private struct LeaseRow: View {
    let row: WorkspaceLeaseViewerRow

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: row.held ? "arrow.down.circle" : "arrow.up.circle")
                .foregroundStyle(row.isWarm ? Color.orange : Color.teal)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.title)
                Text(row.detail).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            if let parked = row.parked {
                Label(parked, systemImage: "tray.full")
                    .font(.caption).foregroundStyle(.orange)
                    .help("Guest writes the owner kept its own edit over; see Parked Edits")
            }
            Text(row.state)
                .font(.caption).foregroundStyle(row.isWarm ? Color.orange : Color.secondary)
        }
        .font(.callout)
    }
}
