import SwiftUI
import NucleicCore

/// The Mesh Viewer's **Standby** section (hydrangea/docs/HYDRANGEA_SESSION_MIRRORS_B9_PLAN.md W0):
/// the chats this Mac owns that the node's election left with no standby, grouped by why, and why
/// each Mac is not one ("atlas: doesn't hold this project's key; iPhone: can't run chats"). Shown
/// only while a chat has no standby. Read-only; the reasons come from the node's election
/// (`AppStore.standbyNoneRows`), polled with the viewer's other sources.
struct HydrangeaStandbySection: View {
    @Environment(AppStore.self) private var store
    @State private var rows: [StandbyNoneRow] = []

    var body: some View {
        // One container, so `.task` below runs once whether or not there are rows.
        VStack(alignment: .leading, spacing: 6) {
            if !rows.isEmpty {
                Text("Standby").font(.headline)
                StandbyNoneRows(rows: rows)
            }
        }
        .task {
            while !Task.isCancelled {
                rows = store.standbyNoneRows()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

/// The "Standby: none" lines, one per group of chats with the same reasons, shared by the Mesh
/// Viewer and Settings ▸ Standby Mac.
struct StandbyNoneRows: View {
    let rows: [StandbyNoneRow]

    var body: some View {
        ForEach(rows) { row in
            VStack(alignment: .leading, spacing: 1) {
                Text(row.heading)
                Text("Standby: none (\(row.why))")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
