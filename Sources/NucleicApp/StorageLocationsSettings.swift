import AppKit
import NucleicCore
import SwiftUI

/// Settings ▸ Disk Space ▸ "Where Nucleic keeps your data": the five relocatable roots, where each
/// one currently is, and the move that puts it somewhere else.
///
/// The reason this exists is Hydrangea's All Copies mode, which asks one Mac to carry the mesh's
/// entire storage burden on the boot volume. Moving that store to an external drive is the answer,
/// and once one root can move the others may as well — a Mac short on space is short on space for
/// VM images and container clones too.
struct StorageLocationsSection: View {
    @Environment(AppStore.self) private var store
    @State private var model = StorageLocationsModel()

    var body: some View {
        Section("Where Nucleic keeps your data") {
            Text("Each of these can live on another drive — an external disk for Hydrangea's "
                 + "Copies, say. Nucleic copies the data, checks it arrived intact, and only then "
                 + "removes the original; if anything goes wrong it stays exactly where it was.")
                .settingsCaption()

            ForEach(StorageDomain.allCases) { domain in
                row(domain)
            }
        }
        .task { await model.start(locations: store.storageLocations) }
        .sheet(isPresented: $model.showingSheet) {
            StorageMoveSheet(model: model, store: store)
        }
    }

    @ViewBuilder private func row(_ domain: StorageDomain) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(domain.displayName).font(.callout.weight(.medium))
                if model.isOverridden(domain) {
                    Text("Moved")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.18), in: Capsule())
                }
                Spacer()
                Text(model.sizeLabel(domain)).settingsCaption().monospacedDigit()
            }
            Text(domain.explanation).settingsCaption()
            HStack(spacing: 8) {
                Text(model.path(domain))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(model.path(domain))
                Spacer()
                Button("Reveal") { model.reveal(domain) }
                    .buttonStyle(.link).font(.caption)
                if model.isOverridden(domain) {
                    Button("Move Back") { model.beginReturnToDefault(domain) }
                        .font(.caption)
                }
                Button("Move…") { model.beginMove(domain) }
                    .font(.caption)
            }
            .disabled(model.isBusy)
        }
        .padding(.vertical, 2)
    }
}

/// The same caption styling the rest of Settings uses (its own copy is file-private there).
private extension View {
    func settingsCaption() -> some View {
        self.font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Model

/// The state behind the section: measured sizes, the picked-folder round trip, and the one move
/// that may be in flight.
///
/// One move at a time, deliberately. Each one quiesces the engines that hold its source open, and
/// two overlapping quiesces would fight over the same controllers.
@MainActor
@Observable
final class StorageLocationsModel {
    private(set) var locations = ResolvedStorageLocations.defaults()
    private(set) var sizes: [StorageDomain: Int64] = [:]
    private(set) var measured = false

    /// The move being confirmed or run. Nil when the sheet is down.
    private(set) var move: MoveState?
    var showingSheet = false

    private let relocator = StorageRelocator()
    private var task: Task<Void, Never>?

    var isBusy: Bool { move != nil }

    struct MoveState {
        enum Stage: Equatable {
            case confirming
            case running
            case failed(String)
            /// Done. The app must relaunch: every engine resolved its paths at launch and the
            /// quiesce above left them stopped.
            case finished
        }

        var plan: StorageRelocationPlan
        var stage: Stage = .confirming
        var progress = StorageRelocationProgress(phase: .preparing)
        /// Whether this is the trip back to the default location, which also clears the override.
        var returningToDefault = false
    }

    func start(locations: ResolvedStorageLocations) async {
        self.locations = locations
        guard !measured else { return }
        await refreshSizes()
    }

    func refreshSizes() async {
        let relocator = self.relocator
        let roots = StorageDomain.allCases.map { ($0, locations[$0]) }
        var measurements: [StorageDomain: Int64] = [:]
        for (domain, root) in roots {
            measurements[domain] = await relocator.size(of: root)
        }
        sizes = measurements
        measured = true
    }

    func isOverridden(_ domain: StorageDomain) -> Bool { locations.isOverridden(domain) }

    func path(_ domain: StorageDomain) -> String { locations[domain].path }

    func sizeLabel(_ domain: StorageDomain) -> String {
        guard let bytes = sizes[domain] else { return "…" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    func reveal(_ domain: StorageDomain) {
        let root = locations[domain]
        if FileManager.default.fileExists(atPath: root.path) {
            NSWorkspace.shared.activateFileViewerSelecting([root])
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([root.deletingLastPathComponent()])
        }
    }

    // MARK: Picking

    func beginMove(_ domain: StorageDomain) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message =
            "Choose the folder to keep \(domain.displayName) in. Nucleic will create "
            + "“\(domain.destinationDirectoryName)” inside it."
        panel.prompt = "Choose"
        // `begin()`, not `runModal()`: no nested modal run loop on the main thread.
        Task { [weak self] in
            guard await panel.begin() == .OK, let parent = panel.url, let self else { return }
            await self.preparePlan(domain: domain, parent: parent, returningToDefault: false)
        }
    }

    func beginReturnToDefault(_ domain: StorageDomain) {
        Task { [weak self] in
            await self?.preparePlan(domain: domain, parent: nil, returningToDefault: true)
        }
    }

    private func preparePlan(domain: StorageDomain, parent: URL?, returningToDefault: Bool) async {
        let source = locations[domain]
        let dataRoot = locations.dataRoot
        do {
            let plan: StorageRelocationPlan
            if returningToDefault {
                plan = try await relocator.planReturnToDefault(
                    domain: domain, currentRoot: source, dataRoot: dataRoot)
            } else if let parent {
                plan = try await relocator.plan(
                    domain: domain, currentRoot: source, pickedParent: parent)
            } else {
                return
            }
            move = MoveState(plan: plan, returningToDefault: returningToDefault)
        } catch {
            // A rejected destination is shown in the same sheet as everything else, so the user
            // isn't chasing an alert that vanishes behind Settings.
            move = MoveState(
                plan: StorageRelocationPlan(
                    domain: domain, source: source, destination: source, sourceBytes: 0,
                    sourceFileCount: 0, availableBytes: 0, isSameVolume: true, warnings: []),
                stage: .failed(error.localizedDescription),
                returningToDefault: returningToDefault)
        }
        showingSheet = true
    }

    // MARK: Running

    func confirm(store: AppStore) {
        guard var state = move, state.stage == .confirming else { return }
        state.stage = .running
        move = state
        let plan = state.plan
        let returningToDefault = state.returningToDefault
        let relocator = self.relocator
        // Inherits this method's main-actor isolation, so the state writes below need no hop.
        task = Task {
            do {
                try await relocator.perform(
                    plan,
                    quiesce: { await store.quiesceForStorageRelocation(domain: plan.domain) },
                    progress: { progress in
                        Task { @MainActor in self.move?.progress = progress }
                    })
                if returningToDefault {
                    // The data is back at the default path, so stop recording an override that
                    // now just restates the default.
                    try? await relocator.adopt(domain: plan.domain, root: nil)
                }
                self.move?.stage = .finished
            } catch {
                self.move?.stage = .failed(error.localizedDescription)
            }
        }
    }

    func cancel() {
        task?.cancel()
    }

    /// Close the sheet. Only ever reachable before a move starts or after one has failed — a
    /// finished move leaves "Relaunch" as the only way out.
    func dismiss() {
        move = nil
        showingSheet = false
    }
}

// MARK: - Sheet

/// Confirm → progress → outcome, in one sheet so a long copy never loses its context.
private struct StorageMoveSheet: View {
    @Bindable var model: StorageLocationsModel
    let store: AppStore

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let state = model.move {
                switch state.stage {
                case .confirming: confirming(state)
                case .running: running(state)
                case .failed(let message): failed(state, message)
                case .finished: finished(state)
                }
            }
        }
        .padding(20)
        .frame(width: 460)
        // A move in flight has stopped every engine; dismissing the sheet with Escape would hide
        // that from the user with no way back to it.
        .interactiveDismissDisabled(model.move?.stage != .confirming)
    }

    @ViewBuilder private func confirming(_ state: StorageLocationsModel.MoveState) -> some View {
        Text("Move \(state.plan.domain.displayName)?").font(.headline)
        LabeledContent("From") { path(state.plan.source) }
        LabeledContent("To") { path(state.plan.destination) }
        LabeledContent("Size") {
            Text("\(bytes(state.plan.sourceBytes)) in \(state.plan.sourceFileCount) files")
                .font(.callout)
        }
        if state.plan.isSameVolume {
            Label("Same drive — this is instant; nothing is copied.", systemImage: "bolt.fill")
                .settingsCaption()
        }
        ForEach(state.plan.warnings, id: \.self) { warning in
            Label(warning, systemImage: "exclamationmark.triangle").settingsCaption()
        }
        Text("Nucleic will stop its chats, sandboxes and virtual machines for the move, then "
             + "restart itself when it's done.")
            .settingsCaption()
        HStack {
            Spacer()
            Button("Cancel") { model.dismiss() }.keyboardShortcut(.cancelAction)
            Button("Move") { model.confirm(store: store) }
                .keyboardShortcut(.defaultAction)
                .disabled(state.plan.isNoOp)
        }
    }

    @ViewBuilder private func running(_ state: StorageLocationsModel.MoveState) -> some View {
        Text("Moving \(state.plan.domain.displayName)…").font(.headline)
        ProgressView(value: state.progress.fractionCompleted)
        Text(stageLine(state.progress)).settingsCaption()
        if let item = state.progress.currentItem {
            Text(item).font(.caption.monospaced()).foregroundStyle(.tertiary)
                .lineLimit(1).truncationMode(.middle)
        }
        HStack {
            Spacer()
            // Safe at any point: the source isn't deleted until after the swap is recorded, and a
            // cancelled copy discards its partial destination.
            Button("Cancel") { model.cancel() }
        }
    }

    @ViewBuilder private func failed(_ state: StorageLocationsModel.MoveState, _ message: String)
        -> some View
    {
        Label("Couldn't move \(state.plan.domain.displayName)", systemImage: "xmark.octagon.fill")
            .font(.headline)
        Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
        Text("Nothing was deleted — \(state.plan.domain.displayName) is still at "
             + "“\(state.plan.source.path)”.")
            .settingsCaption()
        HStack {
            Spacer()
            Button("OK") { model.dismiss() }.keyboardShortcut(.defaultAction)
        }
    }

    @ViewBuilder private func finished(_ state: StorageLocationsModel.MoveState) -> some View {
        Label("\(state.plan.domain.displayName) moved", systemImage: "checkmark.circle.fill")
            .font(.headline)
        Text("It's now at “\(state.plan.destination.path)”. Nucleic needs to restart to use it — "
             + "its chats and sandboxes were stopped for the move.")
            .font(.callout).fixedSize(horizontal: false, vertical: true)
        HStack {
            Spacer()
            Button("Relaunch Nucleic") { AppRelaunch.relaunch() }
                .keyboardShortcut(.defaultAction)
        }
    }

    private func path(_ url: URL) -> some View {
        Text(url.path).font(.callout.monospaced()).lineLimit(2).truncationMode(.middle)
            .textSelection(.enabled)
    }

    private func stageLine(_ progress: StorageRelocationProgress) -> String {
        switch progress.phase {
        case .preparing: "Preparing…"
        case .quiescing: "Stopping chats, sandboxes and virtual machines…"
        case .copying:
            progress.totalFiles > 0
                ? "Copied \(bytes(progress.copiedBytes)) of \(bytes(progress.totalBytes)) "
                    + "(\(progress.copiedFiles) of \(progress.totalFiles) files)"
                : "Moving…"
        case .verifying: "Checking the copy matches the original…"
        case .committing: "Recording the new location…"
        case .cleaningUp: "Removing the old copy…"
        case .finished: "Done."
        }
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
}
