// Round 6i, part K, writer K-W2 (`h3-6i-partk-plan.md` section 5 "K-W2", findings K-3 and K-4; report
// `.orchestra-notes/h3-6i-partk-w2.md`): the Build/Run detector reads a project's manifests through a link-free held
// folder with bounded, non-blocking, regular-file-only reads, and Build/Run asks first in a folder an agent can write.
// Every test works in a throwaway scratch folder named `nucleic-tests-6ik2-<8 hex>` under `NSTemporaryDirectory()`
// (resolved with `realpath`, removed in `defer`), with an injected trust snapshot; never the real home, the real data root
// or the real control base (the suite also carries `.hostGitTestTrust`, which installs the process guards and a scratch
// data root). No build, shell or command is ever started: `detect(in:)` only reads. The proof of each test is a value,
// never the elapsed time; the one bounded wait is part K's FIFO watchdog (section 5). Each test names the one edit that
// makes it fail, or says "Pin". The dialogs of `BuildRunControls` and the Terminal panel are views: owner drills D2 and
// D-T1.
#if DEBUG && !os(Windows)
import Foundation
import Synchronization
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import NucleicCore

@Suite("Round 6i (part K, K-W2): Build/Run detection and the confirmation decision", .serialized, .hostGitTestTrust)
struct BuildRunRoundSixIKTests {

    /// `R/wt` is a link an agent made to an outside folder O that holds a Makefile with `build:`: below the root, so
    /// `detect(in: R/wt)` shows no command. A plain `R/real` folder with the same Makefile shows `make build`, and so does
    /// O itself (outside every root): the link, not the content, is what is refused.
    /// Revert (k-detect-link): BuildRunConfig.swift `detect(in:)`, the `guard let folder = try? HeldFolders.open(…)`
    /// line and the held-folder closures back to the path closures (`fm.fileExists(atPath:)` /
    /// `String(contentsOfFile:)`): `detect(in: R/wt)` then finds `make build`.
    @Test func aLinkedFolderShowsNoCommands() throws {
        let scratch = try IK2Scratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let outside = try scratch.folder("outside")
        let makefile = Data("build:\n\techo build\n".utf8)
        try makefile.write(to: URL(fileURLWithPath: outside + "/Makefile"))
        try FileManager.default.createSymbolicLink(atPath: agent + "/wt", withDestinationPath: outside)
        let real = agent + "/real"
        try FileManager.default.createDirectory(atPath: real, withIntermediateDirectories: false)
        try makefile.write(to: URL(fileURLWithPath: real + "/Makefile"))
        let trust = ik2Trust([agent])
        HostGitTrust.$override.withValue(trust) {
            #expect(BuildRunDetector.detect(in: agent + "/wt").isEmpty)
            #expect(BuildRunDetector.detect(in: agent + "/real").map(\.command) == ["make build"])
            #expect(BuildRunDetector.detect(in: outside).map(\.command) == ["make build"])
            #expect(BuildRunDetector.detect(in: agent + "/missing").isEmpty)
            #expect(BuildRunDetector.detect(in: "relative/folder").isEmpty)
        }
    }

    /// An exempt project (a folder outside every agent-writable root) whose `Makefile` is a link to `real.mk` in the same
    /// folder: the final link is followed, `make build` is detected with `Makefile` as its source. A `package.json` that is
    /// a link to a file elsewhere is read too. Pin ("exempt projects are unchanged").
    @Test func aLinkedManifestIsStillRead() throws {
        let scratch = try IK2Scratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let exempt = try scratch.folder("exempt")
        let other = try scratch.folder("other")
        try Data("build:\n\techo build\n".utf8).write(to: URL(fileURLWithPath: exempt + "/real.mk"))
        try FileManager.default.createSymbolicLink(atPath: exempt + "/Makefile", withDestinationPath: "real.mk")
        try Data(#"{"scripts":{"dev":"x"}}"#.utf8).write(to: URL(fileURLWithPath: other + "/real.json"))
        try FileManager.default.createSymbolicLink(
            atPath: exempt + "/package.json", withDestinationPath: other + "/real.json")
        let trust = ik2Trust([agent])
        HostGitTrust.$override.withValue(trust) {
            let found = BuildRunDetector.detect(in: exempt)
            #expect(found.map(\.command) == ["make build", "npm run dev"], "\(found.map(\.command))")
            #expect(found.first { $0.command == "make build" }?.source == "Makefile")
            #expect(found.first { $0.command == "npm run dev" }?.source == "package.json")
        }
    }

    /// Build and Run ask first in a folder an agent can write: `R/wt` (a real folder, then a link) with `R` a root, asked in
    /// both spellings of the scratch folder (`/var/…` as `NSTemporaryDirectory()` gives it and `/private/var/…`), asks; a
    /// folder outside every root does not; an empty path asks; the nil answer asks and "outside" does not.
    /// Revert (k-askbuild): HostWriteSafety.swift `BuildRunCaution.needsConfirmation(workingDirectory:)` body → `false`
    /// (also fails K-W0's `theDecisionsAreAsPlanned`): the two "asks" rows then fail.
    @Test func buildInAnAgentFolderAsksFirst() throws {
        let scratch = try IK2Scratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let outside = try scratch.folder("outside")
        try FileManager.default.createDirectory(atPath: agent + "/wt", withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: agent + "/link", withDestinationPath: outside)
        let trust = ik2Trust([agent])
        let givenAgent = scratch.given + "/agent"
        HostGitTrust.$override.withValue(trust) {
            #expect(BuildRunCaution.needsConfirmation(workingDirectory: agent + "/wt"))
            #expect(BuildRunCaution.needsConfirmation(workingDirectory: givenAgent + "/wt"))
            #expect(BuildRunCaution.needsConfirmation(workingDirectory: GitWorktreeManager.canonical(agent) + "/wt"))
            #expect(BuildRunCaution.needsConfirmation(workingDirectory: agent + "/link"))
            #expect(BuildRunCaution.needsConfirmation(workingDirectory: agent))
            #expect(!BuildRunCaution.needsConfirmation(workingDirectory: outside))
            #expect(!BuildRunCaution.needsConfirmation(workingDirectory: scratch.given + "/outside"))
            #expect(BuildRunCaution.needsConfirmation(workingDirectory: ""))
        }
        #expect(BuildRunCaution.needsConfirmation(insideAgentWritableRoot: nil))
        #expect(BuildRunCaution.needsConfirmation(insideAgentWritableRoot: true))
        #expect(!BuildRunCaution.needsConfirmation(insideAgentWritableRoot: false))
    }
}

// MARK: - Helpers (private to this file)

private func ik2Hex() -> String {
    String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
}

/// A trust snapshot whose only agent-writable roots are `roots`.
private func ik2Trust(_ roots: [String]) -> HostGitTrustSnapshot {
    HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: roots, exemptCommonDirectories: [])
}

private struct IK2SetupFailure: Error {}

/// A scratch folder `nucleic-tests-6ik2-<8 hex>` under `NSTemporaryDirectory()`: `given` as made (on macOS the `/var/…`
/// spelling), `root` its `realpath` (on macOS `/private/var/…`). Removed by `cleanup`, only when its name is ours.
private struct IK2Scratch {
    let given: String
    let root: String

    init() throws {
        let made = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6ik2-" + ik2Hex())
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        guard let resolved = realpath(made, nil) else { throw IK2SetupFailure() }
        defer { free(resolved) }
        given = made
        root = String(cString: resolved)
    }

    func path(_ name: String) -> String { root + "/" + name }

    /// Makes the real folder `<root>/<name>` and returns its path.
    func folder(_ name: String) throws -> String {
        let made = path(name)
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: false)
        return made
    }

    func cleanup() {
        guard HostPathBytes.lastComponent(root).hasPrefix("nucleic-tests-6ik2-") else { return }
        try? FileManager.default.removeItem(atPath: root)
    }
}
#endif
