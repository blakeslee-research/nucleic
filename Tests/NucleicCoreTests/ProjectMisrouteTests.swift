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

    // MARK: - Message paths and knowledge anchors

    // MARK: - Path extraction

    // MARK: - Carried prompt

    // MARK: - Throttle

}
