import NucleicCore
import SwiftUI
import HydrangeaNode

/// Manual Resuscitate (docs/AGENT_RESUSCITATION.md §10 item 2): the sessions of Macs this one can
/// no longer reach, each rebuildable here once the relay confirms its Mac is gone. Nothing is
/// offered on a Mac that is merely unreachable from here (decision 4): the relay's word is the
/// only confirmation, and there is no override.
struct ResuscitationSection: View {
    @Environment(AppStore.self) private var store

    @State private var presence: [String: HydrangeaRelayPresenceProbeResult] = [:]
    @State private var checking: Set<String> = []
    @State private var eligibility: [SessionID: HydrangeaResuscitationEligibility] = [:]
    @State private var running: Set<SessionID> = []
    @State private var confirming: HydrangeaResuscitationCandidate?
    @State private var failure: String?

    private struct OwnerGroup: Identifiable {
        let owner: String
        let candidates: [HydrangeaResuscitationCandidate]
        var id: String { owner }
    }

    /// Candidates of Macs not connected right now, grouped by Mac.
    private var groups: [OwnerGroup] {
        let connected = Set(store.meshPeers.filter(\.connected).map(\.deviceID))
        let offline = (store.resuscitationCandidates ?? [:]).values
            .filter { !connected.contains($0.ownerDeviceID) }
        return Dictionary(grouping: offline, by: \.ownerDeviceID)
            .map { owner, candidates in
                OwnerGroup(
                    owner: owner,
                    candidates: candidates.sorted { $0.summary.updatedAt > $1.summary.updatedAt })
            }
            .sorted { store.meshHostLabel($0.owner) < store.meshHostLabel($1.owner) }
    }

    var body: some View {
        let groups = self.groups
        if !groups.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Sessions on Macs that went offline")
                    .font(.headline)
                Text("When a Mac stops answering, its sessions can continue here from the last "
                    + "snapshot this Mac holds. You can do this only after the relay confirms "
                    + "that Mac is gone, not just unreachable from here.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(groups) { group in
                    ownerGroup(group)
                }
                if let failure {
                    Text(failure)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
            .confirmationDialog(
                confirmationTitle, isPresented: confirmingBinding, titleVisibility: .visible,
                presenting: confirming
            ) { candidate in
                Button("Resuscitate on This Mac") { resuscitate(candidate) }
                Button("Cancel", role: .cancel) {}
            } message: { candidate in
                Text(confirmationMessage(candidate))
            }
        }
    }

    // MARK: Groups

    private func ownerGroup(_ group: OwnerGroup) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "desktopcomputer.trianglebadge.exclamationmark")
                    .foregroundStyle(.orange)
                Text(store.meshHostLabel(group.owner))
                    .font(.callout.weight(.semibold))
                Text(presenceLabel(group.owner))
                    .font(.caption)
                    .foregroundStyle(presence[group.owner] == .hostAbsent ? .orange : .secondary)
                Spacer(minLength: 0)
                Button("Check Again") { Task { await check(group) } }
                    .controlSize(.small)
                    .disabled(checking.contains(group.owner))
            }
            ForEach(group.candidates, id: \.sessionID) { candidate in
                candidateRow(candidate)
            }
        }
        .task(id: group.owner) { await check(group) }
    }

    private func candidateRow(_ candidate: HydrangeaResuscitationCandidate) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(candidate.summary.title.isEmpty ? "Untitled chat" : candidate.summary.title)
                    .font(.callout)
                    .lineLimit(1)
                Text(rowDetail(candidate))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if running.contains(candidate.sessionID) {
                ProgressView().controlSize(.small)
            } else {
                Button("Resuscitate on This Mac…") {
                    failure = nil
                    confirming = candidate
                }
                .controlSize(.small)
                .disabled(!canResuscitate(candidate))
            }
        }
        .padding(.leading, 26)
    }

    // MARK: State

    private func canResuscitate(_ candidate: HydrangeaResuscitationCandidate) -> Bool {
        presence[candidate.ownerDeviceID] == .hostAbsent
            && eligibility[candidate.sessionID] == .eligible
            && running.isEmpty
    }

    /// Asks the relay about the Mac, and works out each of its sessions' eligibility.
    private func check(_ group: OwnerGroup) async {
        checking.insert(group.owner)
        defer { checking.remove(group.owner) }
        presence[group.owner] = await store.confirmOwnerGone(group.owner)
        for candidate in group.candidates {
            eligibility[candidate.sessionID] = await store.resuscitationEligibility(candidate)
        }
    }

    private func resuscitate(_ candidate: HydrangeaResuscitationCandidate) {
        running.insert(candidate.sessionID)
        Task {
            defer { running.remove(candidate.sessionID) }
            do {
                try await store.resuscitateSession(candidate.sessionID)
            } catch {
                failure = message(for: error, candidate: candidate)
                presence[candidate.ownerDeviceID] = nil
            }
        }
    }

    private var confirmingBinding: Binding<Bool> {
        Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } })
    }

    // MARK: Copy

    private func presenceLabel(_ owner: String) -> String {
        if checking.contains(owner) { return "Asking the relay…" }
        switch presence[owner] {
        case .hostAbsent: return "Gone, confirmed by the relay"
        case .hostPresent: return "Still online, just not reachable from here"
        case .unreachable: return "Couldn't reach the relay to confirm"
        case nil: return ""
        }
    }

    private func rowDetail(_ candidate: HydrangeaResuscitationCandidate) -> String {
        let project = candidate.summary.projectName
        switch eligibility[candidate.sessionID] {
        case .mirrorIncomplete:
            return "\(project) · This Mac's copy of the conversation is incomplete"
        case .noCodeSource:
            return "\(project) · Add this project on this Mac first"
        case .optedOut:
            return "\(project) · Resuscitation is turned off for this project on this Mac"
        case .eligible, nil:
            return project
        }
    }

    private var confirmationTitle: String {
        guard let confirming else { return "" }
        let title = confirming.summary.title.isEmpty ? "this chat" : "“\(confirming.summary.title)”"
        return "Resuscitate \(title) on this Mac?"
    }

    private func confirmationMessage(_ candidate: HydrangeaResuscitationCandidate) -> String {
        let owner = store.meshHostLabel(candidate.ownerDeviceID)
        return "It continues from the last snapshot this Mac holds: the conversation, the "
            + "agent's memory where it was saved, and code to within about 20 seconds of when "
            + "\(owner) went silent. Lost: the turn that was running, any pending approvals, and "
            + "anything running in its terminal or containers. If \(owner) comes back, it hands "
            + "the session over and stops."
    }

    private func message(
        for error: Error, candidate: HydrangeaResuscitationCandidate
    ) -> String {
        let owner = store.meshHostLabel(candidate.ownerDeviceID)
        switch error as? HydrangeaResuscitationError {
        case .ownerNotConfirmedGone:
            return "\(owner) answered again, so the session stays with it."
        case .alreadyRunning:
            return "That session is already being resuscitated."
        case .alreadyHere:
            return "That session already runs on this Mac."
        case .noMirroredTranscript:
            return "This Mac has no copy of that conversation."
        case .projectNotHere:
            return "Add the project “\(candidate.summary.projectName)” on this Mac first."
        case .noCodeSource:
            return "This Mac has neither Copies of that session's code nor a pushed branch to "
                + "rebuild it from."
        case .needsDirectLink:
            return "The Copies for that session are on a Mac this one can only reach over a "
                + "direct link. Connect them, then try again."
        case .ownershipChanged:
            return "\(owner) no longer owns that session, so it was left alone."
        case .invalidCandidate:
            return "That session can't be resuscitated automatically."
        case .worktreeInUse:
            return "Another chat on this Mac uses that session's worktree, so it was left alone."
        case nil:
            return "Couldn't resuscitate the session: \(error.localizedDescription)"
        }
    }
}
