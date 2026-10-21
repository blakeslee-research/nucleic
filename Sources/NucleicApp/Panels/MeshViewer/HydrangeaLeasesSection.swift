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

    var body: some View {
        Group {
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
