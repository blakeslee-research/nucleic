import Foundation
import Testing

@testable import NucleicCore

@MainActor
@Suite(
    "Autoship push — pull-request suggestion", .serialized,
    .isolatedContainerSettings)
struct AutoshipPRSuggestionTests {
    private typealias Suggestion = AppStore.AutoshipPRSuggestion
    private typealias Eligibility = AppStore.AutoshipPRSuggestionEligibility
    private typealias Registry = AppStore.AutoshipPRSuggestionRegistry

    private let sessionID = SessionID(rawValue: "session-a")
    private let projectID = ProjectID(rawValue: "project-a")
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func eligible() -> Eligibility {
        Eligibility(
            sessionID: sessionID,
            projectID: projectID,
            isLocal: true,
            isArchived: false,
            projectIsMuted: false,
            worktreePath: "/tmp/worktree",
            branch: "nucleic/feature",
            proposedBase: "main",
            hasPullRequestURL: false,
            hasPullRequestNumber: false,
            hasOpenPullRequest: false,
            githubIsAvailable: true)
    }

    private func make(
        _ eligibility: Eligibility, commit: String = "aaaaaaaa",
        createdAt: Date? = nil
    ) -> Suggestion? {
        Suggestion.makeIfEligible(
            eligibility, remote: "origin/nucleic/feature", commit: commit,
            createdAt: createdAt ?? now)
    }

    private func suggestion(
        session: String = "session-a", project: String = "project-a",
        commit: String = "aaaaaaaa", createdAt: Date? = nil
    ) -> Suggestion {
        Suggestion(
            sessionID: SessionID(rawValue: session),
            projectID: ProjectID(rawValue: project),
            branch: "nucleic/feature", remote: "origin/nucleic/feature",
            commit: commit, proposedBase: "main", createdAt: createdAt ?? now)
    }

    @Test func eligiblePushBuildsTheCompleteSuggestion() throws {
        let value = try #require(make(eligible()))
        #expect(value.sessionID == sessionID)
        #expect(value.projectID == projectID)
        #expect(value.branch == "nucleic/feature")
        #expect(value.remote == "origin/nucleic/feature")
        #expect(value.commit == "aaaaaaaa")
        #expect(value.proposedBase == "main")
        #expect(value.createdAt == now)
    }

    @Test func everyEligibilityGuardRejectsSilently() {
        var input = eligible()
        input.sessionID = nil
        #expect(make(input) == nil)

        input = eligible()
        input.isLocal = false
        #expect(make(input) == nil)

        input = eligible()
        input.isArchived = true
        #expect(make(input) == nil)

        input = eligible()
        input.projectID = nil
        #expect(make(input) == nil)

        input = eligible()
        input.projectIsMuted = true
        #expect(make(input) == nil)

        input = eligible()
        input.worktreePath = nil
        #expect(make(input) == nil)
        input.worktreePath = ""
        #expect(make(input) == nil)

        input = eligible()
        input.branch = nil
        #expect(make(input) == nil)
        input.branch = ""
        #expect(make(input) == nil)

        input = eligible()
        input.hasPullRequestURL = true
        #expect(make(input) == nil)

        input = eligible()
        input.hasPullRequestNumber = true
        #expect(make(input) == nil)

        input = eligible()
        input.hasOpenPullRequest = true
        #expect(make(input) == nil)

        input = eligible()
        input.githubIsAvailable = false
        #expect(make(input) == nil)

        input = eligible()
        input.proposedBase = nil
        #expect(make(input) == nil)
    }

    @Test func identityIsSessionAndCommitAndDuplicatePublicationDoesNotChurn() throws {
        let first = suggestion()
        let replay = suggestion(createdAt: now.addingTimeInterval(30))
        let laterPush = suggestion(commit: "bbbbbbbb", createdAt: now.addingTimeInterval(60))
        let otherSession = suggestion(session: "session-b")

        #expect(first.identity == replay.identity)
        #expect(first.identity != laterPush.identity)
        #expect(first.identity != otherSession.identity)

        var registry = Registry()
        registry.publish(first)
        registry.publish(replay)
        #expect(registry.suggestion(for: sessionID)?.createdAt == now)

        registry.publish(laterPush)
        registry.dismiss(first)  // a delayed action from the old card cannot remove the new push
        #expect(registry.suggestion(for: sessionID) == laterPush)
        registry.dismiss(laterPush)
        #expect(registry.suggestion(for: sessionID) == nil)
    }

    @Test func projectionFollowsSelectionWithoutDiscardingBackgroundEntries() {
        let first = suggestion()
        let second = suggestion(session: "session-b", commit: "bbbbbbbb")
        var registry = Registry()
        registry.publish(first)
        registry.publish(second)

        #expect(registry.projected(
            for: first.sessionID, isLocalOpenSession: true, isRetired: false) == first)
        #expect(registry.projected(
            for: second.sessionID, isLocalOpenSession: true, isRetired: false) == second)
        #expect(registry.projected(
            for: first.sessionID, isLocalOpenSession: false, isRetired: false) == nil)
        #expect(registry.projected(
            for: first.sessionID, isLocalOpenSession: true, isRetired: true) == nil)
        #expect(registry.projected(
            for: nil, isLocalOpenSession: true, isRetired: false) == nil)

        // Projection never consumes: returning from another chat reveals the original entry.
        #expect(registry.suggestion(for: first.sessionID) == first)
        #expect(registry.suggestion(for: second.sessionID) == second)
    }

    @Test func registryEvictsBySessionAndProject() {
        let first = suggestion()
        let sameProject = suggestion(session: "session-b", commit: "bbbbbbbb")
        let otherProject = suggestion(
            session: "session-c", project: "project-b", commit: "cccccccc")
        var registry = Registry()
        registry.publish(first)
        registry.publish(sameProject)
        registry.publish(otherProject)

        registry.removeAll(sessionID: first.sessionID)
        #expect(registry.suggestion(for: first.sessionID) == nil)
        #expect(registry.suggestion(for: sameProject.sessionID) == sameProject)
        #expect(registry.suggestion(for: otherProject.sessionID) == otherProject)

        registry.removeAll(projectID: projectID)
        #expect(registry.suggestion(for: sameProject.sessionID) == nil)
        #expect(registry.suggestion(for: otherProject.sessionID) == otherProject)
    }

    @Test func closingPullRequestRestoresItsExistingListOrigin() async throws {
        let database = try GRDBMetadataStore(path: nil)
        let project = Project(
            id: projectID, name: "first", rootPath: "/tmp/first", defaultBranch: "main")
        try await database.saveProject(project)
        let store = AppStore(
            database: database, worktrees: GitWorktreeManager(),
            transcriptsDir: URL(fileURLWithPath: "/tmp/pull-request-selection-origin")
        ) { _ in
            ScriptedBackend { _, _ in }
        }
        await store.loadProjects()

        store.openProjectPullRequests(projectID)
        store.openPullRequestDetail(root: project.rootPath, number: 7, from: projectID)
        store.openPullRequestDetail(root: project.rootPath, number: 7)
        #expect(store.openPullRequestDetail?.originProjectPullRequests == projectID)

        store.closePullRequestDetail()
        #expect(store.openPullRequestDetail == nil)
        #expect(store.openProjectPullRequests == projectID)
    }

    @Test func muteClearsOnlyThatProjectsSuggestionsAndPersistsTheFlag() async throws {
        let database = try GRDBMetadataStore(path: nil)
        let firstProject = Project(
            id: projectID, name: "first", rootPath: "/tmp/first", defaultBranch: "main")
        let secondProject = Project(
            id: ProjectID(rawValue: "project-b"), name: "second", rootPath: "/tmp/second",
            defaultBranch: "main")
        try await database.saveProject(firstProject)
        try await database.saveProject(secondProject)

        let store = AppStore(
            database: database, worktrees: GitWorktreeManager(),
            transcriptsDir: URL(fileURLWithPath: "/tmp/autoship-pr-suggestion-transcripts")
        ) { _ in
            ScriptedBackend { _, _ in }
        }
        await store.loadProjects()

        let first = suggestion()
        let sameProject = suggestion(session: "session-b", commit: "bbbbbbbb")
        let otherProject = suggestion(
            session: "session-c", project: "project-b", commit: "cccccccc")
        store.publishAutoshipPRSuggestion(first)
        store.publishAutoshipPRSuggestion(sameProject)
        store.publishAutoshipPRSuggestion(otherProject)

        await store.muteAutoshipPRSuggestions(projectID: projectID)

        #expect(store.autoshipPRSuggestion(for: first.sessionID) == nil)
        #expect(store.autoshipPRSuggestion(for: sameProject.sessionID) == nil)
        #expect(store.autoshipPRSuggestion(for: otherProject.sessionID) == otherProject)
        let persisted = try #require(
            try await database.loadProjects().first(where: { $0.id == projectID }))
        #expect(persisted.suppressPushPRPrompt)
        #expect(!secondProject.suppressPushPRPrompt)
    }

    @Test func dismissConsumesOnlyTheRenderedSuggestion() {
        let database = try! GRDBMetadataStore(path: nil)
        let store = AppStore(
            database: database, worktrees: GitWorktreeManager(),
            transcriptsDir: URL(fileURLWithPath: "/tmp/autoship-pr-suggestion-verbs")
        ) { _ in
            ScriptedBackend { _, _ in }
        }
        let first = suggestion()
        let later = suggestion(commit: "bbbbbbbb")

        store.publishAutoshipPRSuggestion(first)
        store.publishAutoshipPRSuggestion(later)
        store.dismissAutoshipPRSuggestion(first)
        #expect(store.autoshipPRSuggestion(for: sessionID) == later)
        store.dismissAutoshipPRSuggestion(later)
        #expect(store.autoshipPRSuggestion(for: sessionID) == nil)
    }
}
