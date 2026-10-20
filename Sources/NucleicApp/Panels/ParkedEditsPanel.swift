import SwiftUI
import NucleicCore

/// Settings ▸ Hydrangea ▸ Devices ▸ Live sync (experimental): the `nucleic.convergence.implicitLocks`
/// switch and the way into the parked-edit list (B5 phase 4).
///
/// With the switch on, an edit made in a project folder streams to the other Macs only while this
/// Mac holds the file's lock; an edit it cannot take is *parked* instead of streamed. The switch
/// was held back until this surface existed, so a parked edit is never invisible.
struct ParkedEditsSettingsSection: View {
    @Environment(AppStore.self) private var store
    @AppStorage("nucleic.convergence.implicitLocks") private var implicitLocks = false
    @State private var showParked = false
    @State private var parkedCount: Int?

    var body: some View {
        Section("Live sync (experimental)") {
            Toggle("Lock files while I edit them", isOn: $implicitLocks)
            Text("Experimental. When on, an edit you make in a project folder reaches your other "
                + "Macs only while this Mac holds that file's lock, so two Macs can't overwrite "
                + "each other's changes. If another Mac holds the lock, your edit is parked "
                + "instead of sent. Turning it on applies from the next edit; turning it off "
                + "fully applies after Nucleic relaunches.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                showParked = true
            } label: {
                HStack {
                    Text("Parked edits…")
                    Spacer(minLength: 8)
                    if let parkedCount, parkedCount > 0 {
                        Text("\(parkedCount)").foregroundStyle(.secondary)
                    }
                }
            }
            .buttonStyle(.borderless)
        }
        .task {
            parkedCount = await store.parkedEditsProvider().parkedEdits().count
        }
        .sheet(isPresented: $showParked) {
            ParkedEditsPanel()
                .frame(minWidth: 560, minHeight: 380)
        }
    }
}

/// Edits set aside because another holder had their path's lock (B5 phase 4): path, when, who has
/// the lock, and Retry / Discard. The rows, wording and which actions are available come from
/// `ParkedEditsModel`; the provider behind it is the node's own parked state
/// (`ParkedEditsNodeProvider`) and, on a Mac with no node, the aside copies on disk
/// (`ParkedEditsDiskScanner`). With only the disk view there is nothing true to retry or discard,
/// so both buttons stay disabled and say why.
struct ParkedEditsPanel: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var model: ParkedEditsModel?
    @State private var provider: (any ParkedEditsProviding)?
    /// The row whose Discard awaits confirmation: the one action that loses the edit.
    @State private var discarding: ParkedEditsModel.Row?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(model?.headline ?? "Parked edits").font(.headline)
                Spacer()
                Button("Refresh") { Task { await refresh() } }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            if let model {
                if model.isEmpty {
                    ContentUnavailableView(
                        "Nothing parked", systemImage: "lock.open",
                        description: Text("Edits that couldn't be sent because another Mac held "
                            + "the file's lock appear here."))
                } else {
                    List {
                        ForEach(model.groups) { group in
                            Section(group.projectName) {
                                ForEach(group.rows) { row in
                                    ParkedEditRow(
                                        row: row, capabilities: model.capabilities,
                                        onRetry: { act { await $0.retry(row.edit) } },
                                        onDiscard: { discarding = row })
                                }
                            }
                        }
                    }
                    .listStyle(.inset)
                }
                if let note = model.actionsNote {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
                Text(model.footnote)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(16)
        .confirmationDialog(
            "Discard this edit?", isPresented: Binding(
                get: { discarding != nil }, set: { if !$0 { discarding = nil } }),
            presenting: discarding
        ) { row in
            Button("Discard Edit", role: .destructive) {
                act { await $0.discard(row.edit) }
            }
        } message: { row in
            Text("\(row.fileName) goes back to the version your other Macs have. "
                + "Your edit to it is removed.")
        }
        .task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func refresh() async {
        let provider = store.parkedEditsProvider()
        let edits = await provider.parkedEdits()
        let names = await store.parkedEditProjectNames()
        self.provider = provider
        model = ParkedEditsModel.make(
            edits: edits, projectNames: names, capabilities: provider.capabilities,
            holderName: { store.meshHostLabel($0) }, now: Date())
    }

    /// Runs a provider action and shows the result.
    private func act(_ action: @escaping (any ParkedEditsProviding) async -> Void) {
        guard let provider else { return }
        Task {
            await action(provider)
            await refresh()
        }
    }
}

/// One parked path: its name and folder, how long ago and why, and the two actions.
private struct ParkedEditRow: View {
    let row: ParkedEditsModel.Row
    let capabilities: ParkedEditsCapabilities
    let onRetry: () -> Void
    let onDiscard: () -> Void

    private static let unavailable = "Available once the node exposes retry/discard"

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "lock.doc")
                .foregroundStyle(.secondary).frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(row.fileName).font(.callout.weight(.medium))
                    if !row.directory.isEmpty {
                        Text(row.directory).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                Text(detail)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button("Retry", action: onRetry)
                .disabled(!capabilities.canRetry)
                .help(capabilities.canRetry ? "Ask for the lock again now" : Self.unavailable)
            Button("Discard", role: .destructive, action: onDiscard)
                .disabled(!capabilities.canDiscard)
                .help(capabilities.canDiscard
                    ? "Drop this edit and take the version from your other Macs"
                    : Self.unavailable)
        }
        .controlSize(.small)
    }

    private var detail: String {
        [row.sinceText, row.lockText, row.leaseText, row.retryText, row.copiesText]
            .compactMap { $0 }.joined(separator: " · ")
    }
}
