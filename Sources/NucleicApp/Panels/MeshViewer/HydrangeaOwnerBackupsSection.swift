import AppKit
import SwiftUI
import NucleicCore

/// The Mesh Viewer's **Owner backups** section (B9, owner decision 2026-11-08): when a session
/// comes back to this Mac as a mirror, the uncommitted work its worktree held here is backed up
/// before the mirror overwrites it. Those backups are exempt from pruning until you decide, so
/// each is listed with its chat, how many files and bytes it holds, and when it was taken, with
/// Reveal in Finder, Keep (acknowledge: it falls under ordinary pruning again) and Discard
/// (delete it). Shown only while there is a backup to review. The rules live in
/// `HydrangeaOwnerBackupReviewModel`.
struct HydrangeaOwnerBackupsSection: View {
    @Environment(AppStore.self) private var store
    @State private var model: HydrangeaOwnerBackupReviewModel?
    @State private var discarding: HydrangeaOwnerBackupReviewModel.Row?

    var body: some View {
        // One container, so `.task` below runs once whether or not there is anything to show.
        VStack(alignment: .leading, spacing: 6) {
            if let model, !model.isEmpty {
                HStack(spacing: 8) {
                    Text("Owner backups").font(.headline)
                    Text(model.summary).font(.caption).foregroundStyle(.secondary)
                }
                Text("Work you had uncommitted here before a chat came back to this Mac. Kept until you decide.")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(model.rows) { row in
                    BackupRow(
                        row: row, busy: model.busy.contains(row.id),
                        reveal: { reveal(row.backup.path) },
                        keep: { Task { await model.keep(row.id) } },
                        discard: { discarding = row })
                }
            }
        }
        .task {
            let model = self.model ?? HydrangeaOwnerBackupReviewModel(
                source: store.hydrangeaOwnerBackupSource,
                title: { id in
                    store.resuscitationCandidates?[id]?.summary.title
                        ?? store.summaries.first { $0.id == id }?.title ?? id.short
                })
            self.model = model
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .confirmationDialog(
            "Discard this backup?", isPresented: Binding(
                get: { discarding != nil }, set: { if !$0 { discarding = nil } }),
            presenting: discarding
        ) { row in
            Button("Discard \(row.detail)", role: .destructive) {
                discarding = nil
                Task { _ = await model?.discard(row.id) }
            }
            Button("Cancel", role: .cancel) { discarding = nil }
        } message: { row in
            Text("Deletes the saved copies of the changes you had in \(row.title). This cannot be undone.")
        }
    }

    private func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}

private struct BackupRow: View {
    let row: HydrangeaOwnerBackupReviewModel.Row
    let busy: Bool
    let reveal: () -> Void
    let keep: () -> Void
    let discard: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "tray.full").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.title)
                Text(detail).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Reveal", action: reveal)
                .help("Show the backup in Finder")
            Button("Keep", action: keep)
                .help("Acknowledge it: it is no longer listed and ordinary backup pruning applies to it again")
                .disabled(busy)
            Button("Discard", role: .destructive, action: discard)
                .help("Delete the backup")
                .disabled(busy)
        }
        .font(.callout)
        .buttonStyle(.borderless)
    }

    private var detail: String {
        row.detail + " · " + row.backup.createdAt.formatted(.relative(presentation: .named))
    }
}
