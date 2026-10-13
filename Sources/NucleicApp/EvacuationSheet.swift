import AppKit
import SwiftUI
import NucleicCore
import HydrangeaProtocol
import HydrangeaNode

/// "Evacuate this Mac…" (AGENT_EVACUATION R11): move this Mac's chats to the other Macs in the
/// mesh while it is still here to hand them over. It shows the node's plan first — each chat with
/// the Mac it would go to (changeable per row), "Send everything to…", and the chats that have to
/// stay, each with its reason — then runs exactly that plan, with a row-by-row outcome, Cancel,
/// and a summary. It generalizes the old per-peer hand-off sheet: opened with `sendAllTo` it is
/// that flow, and with `scope: .sessions` it is "Send to another Mac…" for a selection.
struct EvacuationSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let scope: HydrangeaEvacuationScope
    /// Closes the window when the sheet is hosted in one (the File ▸ menu path); nil when it is
    /// presented as a sheet, where `dismiss` closes it.
    private let onClose: (() -> Void)?
    @State private var sendAllTo: String?

    init(scope: HydrangeaEvacuationScope = .all, sendAllTo: String? = nil,
         onClose: (() -> Void)? = nil) {
        self.scope = scope
        self.onClose = onClose
        _sendAllTo = State(initialValue: sendAllTo)
    }

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }

    private enum Phase: Equatable { case loading, preview, running, finished }

    /// Where one chat stands once the run is under way.
    private enum RowState: Equatable {
        case waiting
        case moving(refuge: String)
        case moved(refuge: String, ackPending: Bool)
        case stays(reason: String)
    }

    @State private var phase: Phase = .loading
    @State private var plan: HydrangeaEvacuationPlan?
    @State private var selected: Set<SessionID> = []
    @State private var picked = false
    @State private var overrides: [SessionID: String] = [:]
    @State private var rowStates: [SessionID: RowState] = [:]
    @State private var runPlan: HydrangeaEvacuationPlan?
    @State private var cancelling = false
    @State private var failure: String?
    @State private var summary: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Evacuate this Mac").font(.title2).bold()

            if !store.canEvacuate {
                Text("The meshing service isn't running, so there is no other Mac to send chats to. "
                     + "Turn it on in Settings, then try again.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if phase == .loading {
                ProgressView().frame(maxWidth: .infinity, minHeight: 160)
            } else if let shown = runPlan ?? plan, !shown.rows.isEmpty {
                content(shown)
            } else {
                Text("No chats on this Mac need moving.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let failure {
                Text(failure)
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let summary {
                Text(summary).font(.callout.weight(.semibold))
            }

            footer
        }
        .padding(20)
        .frame(width: 520, height: 560)
        .task { await loadPlan() }
    }

    // MARK: Content

    @ViewBuilder
    private func content(_ shown: HydrangeaEvacuationPlan) -> some View {
        if phase == .preview {
            Text("Each chat is quiesced, bundled, and reopened on the Mac you choose. It leaves "
                 + "this Mac as a “Moved to” tombstone. Chats that can't leave stay here.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            sendAllRow
        }
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                let movable = shown.movable
                if !movable.isEmpty {
                    sectionHeader(phase == .preview ? "Moving" : "Chats")
                    ForEach(movable, id: \.sessionID) { row in movableRow(row) }
                }
                let stranded = shown.stranded
                if !stranded.isEmpty {
                    sectionHeader("Staying on this Mac")
                    ForEach(stranded, id: \.sessionID) { row in strandedRow(row) }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(AppTheme.surface, in: .rect(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.hairline, lineWidth: 1))
    }

    private var sendAllRow: some View {
        HStack {
            Text("Send everything to").font(.callout)
            Picker("Send everything to", selection: $sendAllTo) {
                Text("Best available Mac").tag(String?.none)
                ForEach(store.evacuationRefugeChoices) { choice in
                    Text(choice.label).tag(String?.some(choice.id))
                }
            }
            .labelsHidden()
            .fixedSize()
            .onChange(of: sendAllTo) { _, _ in
                overrides = [:]
                Task { await replan() }
            }
            Spacer()
            Button("Refresh") { Task { await replan() } }
                .buttonStyle(.borderless).font(.caption)
        }
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
    }

    private func titleBlock(_ id: SessionID) -> some View {
        let label = store.evacuationRowLabel(id)
        return VStack(alignment: .leading, spacing: 1) {
            Text(label.title).lineLimit(1)
            if !label.project.isEmpty {
                Text(label.project).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private func movableRow(_ row: HydrangeaEvacuationPlan.Row) -> some View {
        HStack(alignment: .center, spacing: 8) {
            if phase == .preview {
                Toggle(isOn: Binding(
                    get: { selected.contains(row.sessionID) },
                    set: { on in
                        if on { selected.insert(row.sessionID) } else { selected.remove(row.sessionID) }
                    })
                ) { titleBlock(row.sessionID) }
                Spacer(minLength: 8)
                refugePicker(row)
            } else {
                titleBlock(row.sessionID)
                Spacer(minLength: 8)
                stateLabel(rowStates[row.sessionID] ?? .waiting)
            }
        }
        if phase == .preview, row.holds.contains(.composerDraft) {
            Text("A follow-up is being typed here, so it's unticked. Tick it to move it anyway.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        if phase == .preview, row.holds.contains(.pipelineBusy) {
            Text("Still shipping its last turn; it moves when that finishes.")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func refugePicker(_ row: HydrangeaEvacuationPlan.Row) -> some View {
        let automatic = row.refuges.first.map { store.meshHostLabel($0) } ?? "—"
        return Picker("Destination", selection: Binding<String?>(
            get: { overrides[row.sessionID] },
            set: { choice in
                overrides[row.sessionID] = choice
                Task { await replan() }
            })
        ) {
            Text("Best available (\(automatic))").tag(String?.none)
            ForEach(store.evacuationRefugeChoices) { choice in
                Text(choice.label).tag(String?.some(choice.id))
            }
        }
        .labelsHidden()
        .fixedSize()
        .disabled(sendAllTo != nil)
    }

    private func strandedRow(_ row: HydrangeaEvacuationPlan.Row) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            titleBlock(row.sessionID)
            Spacer(minLength: 8)
            if phase == .preview {
                Text(reasonText(row.stranded))
                    .font(.caption).foregroundStyle(.orange)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                stateLabel(rowStates[row.sessionID] ?? .stays(reason: reasonText(row.stranded)))
            }
        }
    }

    @ViewBuilder
    private func stateLabel(_ state: RowState) -> some View {
        switch state {
        case .waiting:
            Text("Waiting").font(.caption).foregroundStyle(.secondary)
        case .moving(let refuge):
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text("Moving to \(store.meshHostLabel(refuge))…").font(.caption)
            }
        case .moved(let refuge, let ackPending):
            Label(
                ackPending
                    ? "Moved to \(store.meshHostLabel(refuge)), awaiting confirmation"
                    : "Moved to \(store.meshHostLabel(refuge))",
                systemImage: "checkmark.circle.fill")
                .font(.caption).foregroundStyle(.green)
        case .stays(let reason):
            Text(reason)
                .font(.caption).foregroundStyle(.orange)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func reasonText(_ reason: HydrangeaStrandReason?) -> String {
        reason.map(AppStore.evacuationStrandMessage) ?? ""
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            switch phase {
            case .loading, .preview:
                Button("Cancel") { close() }.keyboardShortcut(.cancelAction)
            case .running:
                Button(cancelling ? "Cancelling…" : "Cancel") { cancelRun() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(cancelling)
            case .finished:
                EmptyView()
            }
            Spacer()
            switch phase {
            case .loading:
                EmptyView()
            case .preview:
                if !movingSelection.isEmpty {
                    Button(movingSelection.count == 1
                           ? "Evacuate 1 chat" : "Evacuate \(movingSelection.count) chats") {
                        start()
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                }
            case .running:
                ProgressView().controlSize(.small)
            case .finished:
                Button("Done") { close() }.keyboardShortcut(.defaultAction)
            }
        }
    }

    /// The previewed rows the user left ticked.
    private var movingSelection: [HydrangeaEvacuationPlan.Row] {
        (plan?.movable ?? []).filter { selected.contains($0.sessionID) }
    }

    // MARK: Planning

    private func request(plan: HydrangeaEvacuationPlan? = nil) -> HydrangeaEvacuationRequest {
        HydrangeaEvacuationRequest(
            scope: scope, refugeOverride: overrides, sendAllTo: sendAllTo, plan: plan)
    }

    private func loadPlan() async {
        guard store.canEvacuate else { return }
        await replan()
    }

    /// Asks the node for a fresh plan under the current picks. Ticks survive: a chat the user
    /// unticked stays unticked, and chats new to the plan arrive ticked unless a follow-up is
    /// being typed to them.
    private func replan() async {
        guard let fresh = await store.evacuationPlan(request()) else { return }
        let previous = Set((plan?.rows ?? []).map(\.sessionID))
        for row in fresh.movable where !previous.contains(row.sessionID) || !picked {
            if row.holds.contains(.composerDraft) { selected.remove(row.sessionID) }
            else { selected.insert(row.sessionID) }
        }
        picked = true
        selected.formIntersection(Set(fresh.movable.map(\.sessionID)))
        plan = fresh
        phase = .preview
    }

    // MARK: Running

    private func start() {
        guard let previewed = plan else { return }
        let chosen = Set(movingSelection.map(\.sessionID))
        // Exactly what was previewed and ticked, plus the chats that stay, so the summary
        // accounts for every chat. The node re-checks each row against a fresh plan.
        let rows = previewed.rows.filter { chosen.contains($0.sessionID) || $0.stranded != nil }
        let executed = HydrangeaEvacuationPlan(id: previewed.id, rows: rows)
        runPlan = executed
        rowStates = [:]
        failure = nil
        summary = nil
        cancelling = false
        phase = .running
        let events = store.evacuationEventStream()
        let runRequest = HydrangeaEvacuationRequest(
            scope: .sessions(rows.map(\.sessionID)), refugeOverride: overrides,
            sendAllTo: sendAllTo, plan: executed)
        Task {
            let listener = Task { @MainActor in
                guard let events else { return }
                for await event in events { apply(event) }
            }
            do {
                let run = try await store.runEvacuation(runRequest)
                finish(run)
            } catch {
                failure = AppStore.evacuationErrorMessage(error)
                runPlan = nil
                phase = .preview
            }
            listener.cancel()
        }
    }

    private func apply(_ event: HydrangeaEvacuationEvent) {
        switch event {
        case .started:
            break
        case .moving(let id, let refuge):
            rowStates[id] = .moving(refuge: refuge)
        case .moved(let id, let outcome):
            switch outcome {
            case .moved(let refuge): rowStates[id] = .moved(refuge: refuge, ackPending: false)
            case .movedAckPending(let refuge): rowStates[id] = .moved(refuge: refuge, ackPending: true)
            default: break
            }
        case .stranded(let id, let reason):
            rowStates[id] = .stays(reason: AppStore.evacuationStrandMessage(reason))
        case .cancelled:
            cancelling = true
        case .finished(let run):
            finish(run)
        }
    }

    /// The run's own outcomes are the last word, whatever progress arrived.
    private func finish(_ run: HydrangeaEvacuationRun) {
        for (id, outcome) in run.outcomes {
            switch outcome {
            case .moved(let refuge): rowStates[id] = .moved(refuge: refuge, ackPending: false)
            case .movedAckPending(let refuge): rowStates[id] = .moved(refuge: refuge, ackPending: true)
            case .refused, .stranded, .cancelled:
                rowStates[id] = .stays(reason: AppStore.evacuationOutcomeMessage(outcome))
            }
        }
        summary = AppStore.evacuationSummary(
            moved: run.movedCount, stranded: run.strandedCount, cancelled: run.cancelled)
        phase = .finished
    }

    private func cancelRun() {
        guard let id = runPlan?.id else { return }
        cancelling = true
        Task { await store.cancelEvacuation(id) }
    }
}

/// Hosts `EvacuationSheet` in its own window for the Window-menu entry, which has no sheet
/// presenter to hang it on. One window per app: reopening brings it forward.
@MainActor
final class EvacuationWindowController: NSObject, NSWindowDelegate {
    static let shared = EvacuationWindowController()

    private var window: NSWindow?

    private override init() { super.init() }

    func open(store: AppStore) {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let content = EvacuationSheet(onClose: { [weak self] in self?.window?.close() })
            .environment(store)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 560),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false)
        window.title = "Evacuate this Mac"
        window.contentViewController = NSHostingController(rootView: content)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = window
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
    }
}
