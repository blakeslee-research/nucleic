import Foundation

private actor ProjectMisroutePromptCheckCache {
    static let shared = ProjectMisroutePromptCheckCache()
    private var messages: [SessionID: String] = [:]

    /// One graph scan per distinct accumulated user-message text. Also closes the race between two
    /// first tool calls; the ordinary AppStore throttle remains the authority for actually firing.
    func claim(_ sessionID: SessionID, message: String) -> Bool {
        guard messages[sessionID] != message else { return false }
        messages[sessionID] = message
        return true
    }
}

/// AppStore's prompt-side wrong-project check. Kept beside the pure matcher rather than in the
/// already-large store: it uses only public store views, then delegates a confirmed hit back to the
/// existing path-side arbiter so the feature toggle, throttle, dirty-work guard, card, and interrupt
/// remain one policy authority.
extension AppStore {
    @MainActor public func projectMisroutePromptTarget(
        sessionID: SessionID
    ) async -> ProjectMisrouteMatch? {
        guard projectMisrouteEnabled,
              let summary = summaries.first(where: { $0.id == sessionID }),
              summary.spawnedBySessionID == nil,
              (summary.diffStat?.filesChanged ?? 0) == 0,
              let project = projects.first(where: { $0.id == summary.projectID })
        else { return nil }

        let message = await liveTranscript(sessionID).compactMap { event -> String? in
            guard case .userText(let chunk) = event.kind else { return nil }
            return chunk.text
        }.joined(separator: "\n")
        guard await ProjectMisroutePromptCheckCache.shared.claim(
            sessionID, message: message)
        else { return nil }
        let references = ProjectMisrouteMessageScope.referencedPaths(in: message)
        guard !references.isEmpty else { return nil }

        let ownRoots = [project.rootPath, project.resolvedTrunkPath, project.resolvedWorktreeBase]
        var candidates = projects.compactMap { other -> ProjectMisrouteCandidate? in
            guard other.id != project.id, !other.isArchived else { return nil }
            return ProjectMisrouteCandidate(
                id: other.id, name: other.name,
                roots: [other.rootPath, other.resolvedTrunkPath, other.resolvedWorktreeBase])
        }

        // An absolute path in the prompt is as strong as one in a tool call and needs no graph I/O.
        if let direct = ProjectMisrouteScope.match(
            paths: references, ownRoots: ownRoots, candidates: candidates)
        {
            return await projectMisrouteTarget(
                sessionID: sessionID, paths: [direct.evidencePath])
        }

        let manager = KnowledgeStoreManager.shared
        let ownKnowledgePaths =
            (try? await manager.existingAnchorPaths(for: project.id)) ?? []
        for index in candidates.indices {
            candidates[index].knowledgePaths =
                (try? await manager.existingAnchorPaths(for: candidates[index].id)) ?? []
        }
        guard let graphMatch = ProjectMisrouteMessageScope.match(
            message: message, ownKnowledgePaths: ownKnowledgePaths, candidates: candidates),
              !graphMatch.targetRoot.isEmpty
        else { return nil }

        // Re-enter the established policy seam with a path beneath the matched project's root.
        // If its toggle/throttle/dirty checks decline, this prompt-side check declines too.
        let attributedPath = ProjectMisrouteScope.attributedPromptPath(
            root: graphMatch.targetRoot, evidencePath: graphMatch.evidencePath)
        guard await projectMisrouteTarget(
            sessionID: sessionID, paths: [attributedPath]) != nil
        else { return nil }
        return graphMatch
    }
}
