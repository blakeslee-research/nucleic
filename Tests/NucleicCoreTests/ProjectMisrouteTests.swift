import Foundation
import Testing

@testable import NucleicCore

/// The misrouted-prompt guard (docs/PROJECT_MISROUTE.md). The rules that matter here are the ones
/// that decide whether a chat gets halted, so they are tested as rules rather than through the
/// store: a false positive stops real work, and a false negative is the bug the feature exists for.
@Suite("Project misroute")
struct ProjectMisrouteTests {
    private func candidate(
        _ name: String, _ roots: [String], id: String = UUID().uuidString,
        knowledgePaths: [String] = []
    ) -> ProjectMisrouteCandidate {
        ProjectMisrouteCandidate(
            id: ProjectID(rawValue: id), name: name, roots: roots,
            knowledgePaths: knowledgePaths)
    }

    @Test("A path under a sibling project's root is a match")
    func siblingRootMatches() {
        let match = ProjectMisrouteScope.match(
            paths: ["/repos/beta/Sources/App.swift"],
            ownRoots: ["/repos/alpha"],
            candidates: [candidate("Beta", ["/repos/beta"])])
        #expect(match?.targetProjectName == "Beta")
        #expect(match?.targetRoot == "/repos/beta")
        #expect(match?.evidencePath == "/repos/beta/Sources/App.swift")
    }

    @Test("Paths inside the session's own roots never match")
    func ownRootsIgnored() {
        let candidates = [candidate("Beta", ["/repos/beta"])]
        #expect(
            ProjectMisrouteScope.match(
                paths: ["/repos/alpha/Sources/App.swift"], ownRoots: ["/repos/alpha"],
                candidates: candidates) == nil)
        // The chat's own worktree lives outside the checkout, and is just as much "here".
        #expect(
            ProjectMisrouteScope.match(
                paths: ["/repos/alpha/.nucleic/worktrees/w1/App.swift"],
                ownRoots: ["/repos/alpha", "/repos/alpha/.nucleic/worktrees/w1"],
                candidates: candidates) == nil)
    }

    @Test("An own root nested inside a candidate root still wins")
    func ownRootBeatsEnclosingCandidate() {
        // A project checked out *inside* another project's tree: work in the inner one is not a
        // misroute just because the outer one contains it.
        let match = ProjectMisrouteScope.match(
            paths: ["/repos/outer/inner/App.swift"],
            ownRoots: ["/repos/outer/inner"],
            candidates: [candidate("Outer", ["/repos/outer"])])
        #expect(match == nil)
    }

    @Test("Matching is by path component, not string prefix")
    func siblingNamePrefixIsNotAMatch() {
        let match = ProjectMisrouteScope.match(
            paths: ["/repos/betamax/App.swift"],
            ownRoots: ["/repos/alpha"],
            candidates: [candidate("Beta", ["/repos/beta"])])
        #expect(match == nil)
    }

    @Test("The innermost candidate root wins")
    func nestedCandidateLongestWins() {
        let match = ProjectMisrouteScope.match(
            paths: ["/repos/beta/vendor/gamma/lib.swift"],
            ownRoots: ["/repos/alpha"],
            candidates: [
                candidate("Beta", ["/repos/beta"]),
                candidate("Gamma", ["/repos/beta/vendor/gamma"]),
            ])
        #expect(match?.targetProjectName == "Gamma")
    }

    @Test("Relative paths are ignored — they resolve inside this chat's own worktree")
    func relativePathsIgnored() {
        let match = ProjectMisrouteScope.match(
            paths: ["Sources/App.swift", "../beta/App.swift", ""],
            ownRoots: ["/repos/alpha"],
            candidates: [candidate("Beta", ["/repos/beta"])])
        #expect(match == nil)
    }

    @Test("Trailing slashes and redundant components normalize")
    func normalizationHandlesUntidyPaths() {
        let match = ProjectMisrouteScope.match(
            paths: ["/repos/beta/./Sources//App.swift"],
            ownRoots: ["/repos/alpha/"],
            candidates: [candidate("Beta", ["/repos/beta/"])])
        #expect(match?.targetProjectName == "Beta")
    }

    @Test("The first offending path in the call is the evidence")
    func firstOffendingPathReported() {
        let match = ProjectMisrouteScope.match(
            paths: ["/repos/alpha/ok.swift", "/repos/beta/one.swift", "/repos/beta/two.swift"],
            ownRoots: ["/repos/alpha"],
            candidates: [candidate("Beta", ["/repos/beta"])])
        #expect(match?.evidencePath == "/repos/beta/one.swift")
    }

    @Test("No candidates, no match")
    func noCandidates() {
        #expect(
            ProjectMisrouteScope.match(
                paths: ["/repos/beta/App.swift"], ownRoots: ["/repos/alpha"], candidates: [])
                == nil)
    }

    // MARK: - Message paths and knowledge anchors

    @Test("Message path extraction handles prose, Markdown, and source locations")
    func messagePathExtraction() {
        let paths = ProjectMisrouteMessageScope.referencedPaths(in: """
            Please fix `Sources/Export/Writer.swift:42:7` and AppConfig.json. See
            https://example.com/docs/guide.html, but ignore ../another/Secret.swift.
            """)
        #expect(paths.contains("Sources/Export/Writer.swift"))
        #expect(paths.contains("AppConfig.json"))
        #expect(!paths.contains(where: { $0.contains("example.com") }))
        #expect(paths.contains("../another/Secret.swift"))
    }

    @Test("A relative prompt path uniquely anchored in another graph is a match")
    func uniqueKnowledgeAnchorMatches() {
        let match = ProjectMisrouteMessageScope.match(
            message: "Fix Sources/Beta/Exporter.swift please",
            ownKnowledgePaths: ["Sources/Alpha/App.swift"],
            candidates: [candidate(
                "Beta", ["/repos/beta"], id: "b",
                knowledgePaths: ["Sources/Beta/Exporter.swift"])])
        #expect(match?.targetProjectName == "Beta")
        #expect(match?.evidencePath == "Sources/Beta/Exporter.swift")
        #expect(match?.evidence == .promptKnowledge)
    }

    @Test("Prompt attribution preserves its evidence kind through the path arbiter")
    func promptAttributionRoundTrips() {
        let path = ProjectMisrouteScope.attributedPromptPath(
            root: "/repos/beta", evidencePath: "Sources/Beta/Exporter.swift")
        let match = ProjectMisrouteScope.match(
            paths: [path], ownRoots: ["/repos/alpha"],
            candidates: [candidate("Beta", ["/repos/beta"])])
        #expect(match?.evidence == .promptKnowledge)
        #expect(match?.evidencePath == "Sources/Beta/Exporter.swift")
    }

    @Test("A bare filename can match a uniquely anchored file")
    func uniqueKnowledgeBasenameMatches() {
        let match = ProjectMisrouteMessageScope.match(
            message: "Update ExportCoordinator.swift",
            ownKnowledgePaths: [],
            candidates: [candidate(
                "Beta", ["/repos/beta"],
                knowledgePaths: ["Sources/Beta/ExportCoordinator.swift"])])
        #expect(match?.targetProjectName == "Beta")
    }

    @Test("A path anchored in the current graph is not foreign evidence")
    func ownKnowledgeAnchorSuppressesMatch() {
        let match = ProjectMisrouteMessageScope.match(
            message: "Update Sources/Shared/App.swift",
            ownKnowledgePaths: ["Sources/Shared/App.swift"],
            candidates: [candidate(
                "Beta", ["/repos/beta"], knowledgePaths: ["Sources/Shared/App.swift"])])
        #expect(match == nil)
    }

    @Test("A path shared by other graphs is ambiguous and fails open")
    func sharedKnowledgeAnchorIsAmbiguous() {
        let path = "Sources/Shared/App.swift"
        let match = ProjectMisrouteMessageScope.match(
            message: "Update \(path)", ownKnowledgePaths: [],
            candidates: [
                candidate("Beta", ["/repos/beta"], knowledgePaths: [path]),
                candidate("Gamma", ["/repos/gamma"], knowledgePaths: [path]),
            ])
        #expect(match == nil)
    }

    @Test("Prompt paths pointing to different projects fail open")
    func conflictingKnowledgeAnchorsFailOpen() {
        let match = ProjectMisrouteMessageScope.match(
            message: "Compare BetaOnly.swift and GammaOnly.swift", ownKnowledgePaths: [],
            candidates: [
                candidate("Beta", ["/repos/beta"], knowledgePaths: ["Sources/BetaOnly.swift"]),
                candidate("Gamma", ["/repos/gamma"], knowledgePaths: ["Sources/GammaOnly.swift"]),
            ])
        #expect(match == nil)
    }

    // MARK: - Path extraction

    @Test("referencedPaths covers the read-class tools, which is what halts before an edit")
    func referencedPathsReadTools() {
        #expect(
            RiskClassifier.referencedPaths(
                toolName: "Read", input: .object(["file_path": .string("/repos/beta/App.swift")]))
                == ["/repos/beta/App.swift"])
        #expect(
            RiskClassifier.referencedPaths(
                toolName: "NotebookRead",
                input: .object(["notebook_path": .string("/repos/beta/n.ipynb")]))
                == ["/repos/beta/n.ipynb"])
        for tool in ["Glob", "Grep", "LS"] {
            #expect(
                RiskClassifier.referencedPaths(
                    toolName: tool, input: .object(["path": .string("/repos/beta")]))
                    == ["/repos/beta"])
        }
    }

    @Test("referencedPaths still covers the edit-class tools, and nothing else")
    func referencedPathsEditToolsAndDefault() {
        #expect(
            RiskClassifier.referencedPaths(
                toolName: "Write", input: .object(["file_path": .string("/repos/beta/App.swift")]))
                == ["/repos/beta/App.swift"])
        // Bash is deliberately absent: a command's paths come from the shell parse.
        #expect(
            RiskClassifier.referencedPaths(
                toolName: "Bash", input: .object(["command": .string("cat /repos/beta/App.swift")]))
                .isEmpty)
        #expect(
            RiskClassifier.referencedPaths(toolName: "WebSearch", input: .object([:])).isEmpty)
    }

    @Test("namedPaths sees a read that only appears in a shell command")
    func namedPathsFromShell() {
        let paths = WorktreeMutationGuard.namedPaths(
            command: "cat /repos/beta/Sources/App.swift", workdir: "/repos/alpha")
        #expect(paths.contains("/repos/beta/Sources/App.swift"))
    }

    // MARK: - Carried prompt

    @Test("A single message is carried byte-identically")
    func carriedSingleMessagePassthrough() {
        let original = "Fix the crash in the exporter, then run the tests."
        #expect(ProjectMisroutePrompt.carried(userMessages: [original]) == original)
    }

    @Test("Several messages are carried in order, with no agent text")
    func carriedMultipleMessagesOrdered() throws {
        let carried = ProjectMisroutePrompt.carried(userMessages: [
            "First thing", "  ", "Second thing",
        ])
        let first = try #require(carried.range(of: "First thing"))
        let second = try #require(carried.range(of: "Second thing"))
        #expect(first.lowerBound < second.lowerBound)
        // The blank message is dropped rather than carried as an empty turn.
        #expect(!carried.contains("---\n\n---"))
    }

    @Test("No messages carries nothing")
    func carriedEmpty() {
        #expect(ProjectMisroutePrompt.carried(userMessages: ["", "   "]).isEmpty)
    }

    @Test("The denial names the project and the path, and forbids a retry")
    func denialText() {
        let denial = ProjectMisroutePrompt.denial(
            match: ProjectMisrouteMatch(
                targetProjectID: ProjectID(rawValue: "b"), targetProjectName: "Beta",
                targetRoot: "/repos/beta", evidencePath: "/repos/beta/App.swift"))
        #expect(denial.contains("Beta"))
        #expect(denial.contains("/repos/beta/App.swift"))
        #expect(denial.lowercased().contains("do not retry"))
    }

    @Test("Stay here's continuation withdraws the stop and names the path")
    func stayContinuationText() {
        let text = ProjectMisroutePrompt.stayContinuation(
            match: ProjectMisrouteMatch(
                targetProjectID: ProjectID(rawValue: "b"), targetProjectName: "Beta",
                targetRoot: "/repos/beta", evidencePath: "/repos/beta/App.swift"),
            fromProjectName: "Alpha")
        #expect(text.contains("Alpha"))
        #expect(text.contains("/repos/beta/App.swift"))
        #expect(text.lowercased().contains("withdrawn"))
        #expect(text.lowercased().contains("continue"))
    }

    // MARK: - Throttle

    @Test("A chat is asked once, and a mute holds")
    func throttleFiresOnceAndMutes() {
        let a = SessionID(rawValue: "a")
        let b = SessionID(rawValue: "b")
        var throttle = ProjectMisrouteThrottle()
        #expect(!throttle.isSuppressed(a))
        throttle.noteFired(a)
        #expect(throttle.isSuppressed(a))
        #expect(!throttle.isSuppressed(b))
        throttle.mute(b)
        #expect(throttle.isSuppressed(b))
    }

    @Test("Teardown forgets the chat")
    func throttleRemoveSession() {
        let a = SessionID(rawValue: "a")
        var throttle = ProjectMisrouteThrottle()
        throttle.noteFired(a)
        throttle.mute(a)
        throttle.removeSession(a)
        #expect(!throttle.isSuppressed(a))
    }
}
