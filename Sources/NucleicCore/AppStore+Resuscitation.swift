import Foundation
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaNode
import HydrangeaTransfer

/// One lane per worktree: a chat resuscitated here whose worktree another chat this Mac owns runs
/// in already (an Orchestra supervisor and its workers share one; the first of them resuscitated
/// here took the path) joins it, as it ran on its owner, instead of the resuscitator clearing the
/// path. Any other chat here at the path (archived, finished, moving, on another branch) stops
/// the resuscitation, so nothing of it is cleared. A chat sharing its worktree with one that comes
/// first records no base, so it never owns (deletes, reclaims) the worktree here. The
/// resuscitator asks through its transfer delegate (`makeHydrangeaResuscitator`).
extension AppStore: HydrangeaResuscitationJoinDelegate {
    public func resuscitationWorktreeUse(
        _ candidate: HydrangeaResuscitationCandidate, at worktree: URL
    ) async -> HydrangeaResuscitationWorktreeUse {
        let id = candidate.sessionID
        let summary = candidate.summary
        // Every chat this Mac holds a row for at the path, live or not; one that moved to another
        // Mac (its tombstone) holds nothing here.
        let users = ((try? await database.loadAllSessions()) ?? []).filter {
            $0.id != id && $0.movedToDeviceID == nil && Self.samePath($0.worktreePath, worktree.path)
        }
        // Joined only from what durability captures: live, not archived, not finished, not moving.
        let live = await hydrangeaCapturableSessionInputs(noteServing: false).first {
            $0.sessionID != id.rawValue && $0.branch == summary.branch
                && Self.samePath($0.worktreePath, worktree.path)
        }
        var holder = HydrangeaResuscitationWorktreeUse.Holder.nobody
        if let live {
            // The base the other chat records for the branch, else where the worktree stands now:
            // kept only by a chat that comes first in the worktree.
            var base = live.baseSHA
            if base?.isEmpty != false {
                base = (try? await GitRunner().checked(["rev-parse", "HEAD"], in: worktree.path))?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            holder = .joinable(
                TransferStagedWorktree(path: worktree, branch: summary.branch, baseSHA: base ?? ""))
        } else if let other = users.first {
            holder = .occupied(other.id)
        }
        // Who comes first in the worktree (`HydrangeaSessionLaneGroups`): the dead owner's other
        // sessions there as its ledger has them, and the chats here at the path (one of the group
        // resuscitated earlier has left the ledger).
        let projectUUID = UUID(uuidString: summary.projectID)
            ?? HydrangeaService.derivedUUID(fromLegacyID: summary.projectID)
        func member(_ id: SessionID, _ parent: SessionID?, _ created: Date?) -> HydrangeaSessionLaneGroups.Member {
            HydrangeaSessionLaneGroups.Member(
                sessionID: id, projectUUID: projectUUID, worktreePath: worktree.path,
                workerParentSessionID: parent, createdAt: created)
        }
        var others = users.map { member($0.id, $0.spawnedBySessionID, $0.createdAt) }
        if let published = summary.worktreePath, !published.isEmpty {
            for other in (resuscitationCandidates ?? [:]).values
            where other.sessionID != id && other.ownerDeviceID == candidate.ownerDeviceID
                && other.summary.projectID == summary.projectID
                && other.summary.worktreePath == published
            {
                others.append(member(
                    other.sessionID, other.summary.workerParentSessionID, other.summary.createdAt))
            }
        }
        let own = member(id, summary.workerParentSessionID, summary.createdAt)
        return HydrangeaResuscitationWorktreeUse(
            holder: holder,
            sharer: others.contains { HydrangeaSessionLaneGroups.precedes($0, own) })
    }
}

/// The two app-side rules the shipped item-2 Resuscitate left open (docs/AGENT_RESUSCITATION.md
/// §10 item 2): which sessions a Mac advertises as rescuable (decision 5's per-project opt-out),
/// and how an arrival by resuscitation reads next to an arrival by transfer. Pure, so the rules
/// are tested without an `AppStore`.
public enum ResuscitationPolicy {
    /// The ownership stamp this Mac publishes for one of its sessions, or nil when it must not be
    /// advertised. The stamp is the existing marker that makes a session a resuscitation
    /// candidate on a peer (decision 2): a summary without it never enters a peer's ledger, and a
    /// connected peer drops a candidate whose summary loses it. So omitting it is the opt-out,
    /// with no new wire field.
    ///
    /// Nil also when the session was moved away, or this Mac does not yet know its own device ID
    /// (a stamp can't be judged without one). The opt-out is per host: it governs what *this* Mac
    /// publishes, so a peer's own setting never changes what this Mac advertises.
    public static func publishedOwnership(
        sessionMovedAway: Bool, localDeviceID: String?, generation: UInt64?, projectOptedOut: Bool
    ) -> SessionOwnership? {
        guard !sessionMovedAway, !projectOptedOut, let localDeviceID else { return nil }
        return SessionOwnership(
            ownerDeviceID: localDeviceID,
            generation: generation ?? SessionOwnership.baselineGeneration)
    }
}

/// How a session that arrived from another Mac is described. A transfer says "Arrived from
/// <Mac>"; a resuscitation, where the source was gone, says "Resuscitated from <Mac>". The
/// pairing mirrors the source's "Moved to <Mac>".
public enum ResuscitationProvenance {
    /// The transfer ID the resuscitator gives its arrivals, `resuscitate-<sessionID>`
    /// (`HydrangeaSessionResuscitator.resuscitate`). A transfer's ID never starts with it.
    public static let transferIDPrefix = "resuscitate-"

    /// Rides `FeedEvent.detail` of a `transferredIn` event for a resuscitation. The kind stays
    /// `transferredIn` so every build still renders the row; only this build words it differently.
    public static let feedDetail = "resuscitated"

    public static func isResuscitation(transferID: String) -> Bool {
        transferID.hasPrefix(transferIDPrefix)
    }

    /// "Resuscitated from <host>" or "Arrived from <host>".
    public static func arrivalLabel(from host: String, byResuscitation: Bool) -> String {
        "\(byResuscitation ? "Resuscitated from" : "Arrived from") \(host)"
    }

    /// The activity-feed headline for a `transferredIn` event.
    public static func feedHeadline(counterpartHostName: String?, detail: String?) -> String {
        arrivalLabel(
            from: counterpartHostName ?? "another Mac", byResuscitation: detail == feedDetail)
    }
}
