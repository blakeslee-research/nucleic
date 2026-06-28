import Foundation
import Testing

@testable import NucleicCore

@Suite("Host-command conflict detection")
struct HostCommandConflictTests {
    private func sim(_ a: String, _ b: String) -> Bool {
        HostCommandConflictDetector.similarity(a, b) != nil
    }

    // MARK: - similarity()

    @Test func identicalCommandsConflict() {
        #expect(sim("swift build", "swift build"))
    }

    @Test func normalizesWhitespaceAndCase() {
        // Trivial formatting/case differences must not defeat the match.
        #expect(sim("SWIFT   build", "swift build"))
        #expect(sim("  make  ", "make"))
    }

    @Test func sameBuildToolDifferentSubcommandConflicts() {
        // The canonical contended case: two ops on the same build toolchain (they share the build
        // directory / toolchain), even though the subcommands differ.
        #expect(sim("swift build", "swift test"))
        #expect(sim("make", "make test"))
        #expect(sim("swift build", "swift build && swift test"))
    }

    @Test func differentBuildToolchainsDoNotConflict() {
        // Different toolchains aren't "similar" — flagging them would false-positive on polyglot
        // repos. (A genuine clash is still escapable, but the default stays conservative.)
        #expect(!sim("swift build", "npm run build"))
        #expect(!sim("cargo build", "go build"))
    }

    @Test func nearIdenticalNonBuildCommandsConflict() {
        // Outside the modelled build category, only a near-identical command (same op, minor
        // arg/flag differences) counts — caught by the token-set Jaccard net.
        #expect(sim("python run.py --fast", "python run.py"))
    }

    @Test func unrelatedReadsDoNotConflict() {
        #expect(!sim("cat a.txt", "cat b.txt"))
        #expect(!sim("ls src", "grep TODO src"))
    }

    @Test func emptyCommandsNeverConflict() {
        #expect(!sim("", "swift build"))
        #expect(!sim("   ", "   "))
    }

    // MARK: - conflicts()

    private func running(_ id: String, _ command: String) -> RunningHostCommand {
        RunningHostCommand(
            sessionID: SessionID(rawValue: id), title: "Session \(id)", command: command,
            startedAt: Date(timeIntervalSince1970: 0))
    }

    @Test func conflictsExcludesOwnSession() {
        // A session never conflicts with its own running entry.
        let running = [running("self", "swift build")]
        let hits = HostCommandConflictDetector.conflicts(
            command: "swift build", sessionID: SessionID(rawValue: "self"), against: running)
        #expect(hits.isEmpty)
    }

    @Test func conflictsFindsSimilarRunningCommandAndNamesSession() {
        let running = [
            running("a", "swift build"),
            running("b", "cat notes.md"),
            running("c", "swift test"),
        ]
        let hits = HostCommandConflictDetector.conflicts(
            command: "swift build", sessionID: SessionID(rawValue: "me"), against: running)
        let ids = Set(hits.map(\.sessionID))
        #expect(ids == [SessionID(rawValue: "a"), SessionID(rawValue: "c")])
        // Each conflict carries the other session's title + command for the in-chat prompt.
        let a = hits.first { $0.sessionID == SessionID(rawValue: "a") }
        #expect(a?.sessionTitle == "Session a")
        #expect(a?.command == "swift build")
        #expect(a?.reason.isEmpty == false)
    }

    @Test func conflictsEmptyWhenNothingSimilarRuns() {
        let running = [running("a", "cat a.txt"), running("b", "ls src")]
        let hits = HostCommandConflictDetector.conflicts(
            command: "swift build", sessionID: SessionID(rawValue: "me"), against: running)
        #expect(hits.isEmpty)
    }
}
