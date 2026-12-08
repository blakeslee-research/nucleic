// Round 6i, part K, writer K-W3 (`h3-6i-partk-plan.md` section 5 "K-W3"; report `.orchestra-notes/h3-6i-partk-w3.md`): the
// default read of a repository's `.mcp.json` (finding K-5). Every test works in a throwaway scratch folder named
// `nucleic-tests-6ik3-<8 hex>` under `NSTemporaryDirectory()` (resolved with `realpath`, removed in `defer`), with an
// injected trust snapshot whose only agent-writable root is a folder of the scratch, and an EMPTY scratch home; never the
// real home, the real data root or the real control base (the suite also carries `.hostGitTestTrust`, which installs the
// process guards). The fixtures hold made-up server names and no credentials. The proof of each test is a value (the
// configs and warnings, the text), never the elapsed time; the one bounded wait is part K's FIFO watchdog (section 5).
// Each test names the one edit that makes it fail, or says "Pin".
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

@Suite("Round 6i (part K, K-W3): the .mcp.json read", .serialized, .hostGitTestTrust)
struct MCPConfigRoundSixIKTests {
    private static let oneServer = #"{"mcpServers":{"demo-server":{"command":"demo-command"}}}"#

    /// `R/.mcp.json` is a named pipe nobody writes to, R an agent-writable root. `importAll` with the DEFAULT reader returns
    /// at once: no `.mcpJSON` config, exactly one warning (M63 for R), and the watchdog (a writer that opens the pipe 5 s
    /// later, which succeeds only while a reader still holds it) finds no reader.
    /// Revert (k-mcp): MCPConfigImporter.swift `defaultFileReader`: the `.mcp.json` branch removed, so the `.mcp.json` goes
    /// through `try? Data(contentsOf: url)` again: the read waits for the watchdog's writer (the test still ends), `fired`
    /// is true and the warnings are no longer M63.
    @Test(.timeLimit(.minutes(2))) func aFifoMCPJSONDoesNotBlockTheResolver() async throws {
        let scratch = try MKScratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let home = try scratch.folder("home")
        #expect(mkfifo(agent + "/.mcp.json", 0o600) == 0)
        let trust = mkTrust([agent])
        await HostGitTrust.$override.withValue(trust) {
            let watched = await mkWatched(agent + "/.mcp.json") {
                MCPConfigImporter.importAll(
                    home: URL(fileURLWithPath: home, isDirectory: true), projectPath: agent, worktree: agent,
                    projectID: UUID(), environment: [:])
            }
            #expect(!watched.fired, "the default reader waited for a writer")
            #expect(watched.value.configs.isEmpty)
            #expect(watched.value.warnings == [HostWriteTexts.mcpFileNotPlain(folder: agent)], "\(watched.value.warnings)")
        }
    }

    /// `R/.mcp.json -> R/other.json` (a link an agent made, inside an agent-writable root) is neither read nor imported: no
    /// config, the one warning is M63, and `other.json` itself (not named `.mcp.json`) is never looked at.
    /// Revert (k-mcp-link): MCPConfigImporter.swift `readRepositoryFile`: `finalLinkAllowed: !AgentWritableFolders.contains(folder)`
    /// → `finalLinkAllowed: true`: the link is followed, `demo-server` is imported and there is no warning.
    @Test func aLinkedMCPJSONInAnAgentFolderIsNotImported() async throws {
        let scratch = try MKScratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let home = try scratch.folder("home")
        try Data(Self.oneServer.utf8).write(to: URL(fileURLWithPath: agent + "/other.json"))
        try FileManager.default.createSymbolicLink(atPath: agent + "/.mcp.json", withDestinationPath: agent + "/other.json")
        let trust = mkTrust([agent])
        await HostGitTrust.$override.withValue(trust) {
            let result = MCPConfigImporter.importAll(
                home: URL(fileURLWithPath: home, isDirectory: true), projectPath: agent, worktree: agent,
                projectID: UUID(), environment: [:])
            #expect(result.configs.isEmpty, "\(result.configs.map(\.name))")
            #expect(result.warnings == [HostWriteTexts.mcpFileNotPlain(folder: agent)], "\(result.warnings)")
        }
    }

}

// MARK: - Helpers

/// Eight lower-case hex digits for a scratch name.
private func mkHex() -> String {
    String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
}

/// A trust snapshot whose only agent-writable roots are `roots`.
private func mkTrust(_ roots: [String]) -> HostGitTrustSnapshot {
    HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: roots, exemptCommonDirectories: [])
}

/// Part K's FIFO watchdog (section 5): 5 s after the start, `open(fifo, O_WRONLY | O_NONBLOCK)`; it succeeds only while a
/// reader holds the FIFO open (or waits in its `open`), and then sets the flag and closes. `body` runs meanwhile; the
/// function then waits (bounded, 60 s, without blocking a thread) for the watchdog to have run, and answers the body's value
/// and the flag.
private func mkWatched<T>(_ fifo: String, during body: () async -> T) async -> (value: T, fired: Bool) {
    let flag = MKWatchdogFlag()
    DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
        let descriptor = open(fifo, O_WRONLY | O_NONBLOCK)
        if descriptor >= 0 {
            flag.fire()
            _ = close(descriptor)
        }
        flag.markRan()
    }
    let value = await body()
    var waited = 0
    while !flag.hasRun && waited < 600 {
        try? await Task.sleep(nanoseconds: 100_000_000)
        waited += 1
    }
    return (value, flag.fired)
}

/// The watchdog's two flags: it fired (a reader was there), it ran.
private final class MKWatchdogFlag: Sendable {
    private let state = Mutex<(fired: Bool, ran: Bool)>((false, false))
    func fire() { state.withLock { $0.fired = true } }
    func markRan() { state.withLock { $0.ran = true } }
    var fired: Bool { state.withLock { $0.fired } }
    var hasRun: Bool { state.withLock { $0.ran } }
}

private struct MKSetupFailure: Error {}

/// A scratch folder `nucleic-tests-6ik3-<8 hex>` under `NSTemporaryDirectory()`: `root` its `realpath` (on macOS the
/// `/private/var/…` spelling). Removed by `cleanup`, only when its name is ours.
private struct MKScratch {
    let root: String

    init() throws {
        let made = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6ik3-" + mkHex())
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        guard let resolved = realpath(made, nil) else { throw MKSetupFailure() }
        defer { free(resolved) }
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
        guard HostPathBytes.lastComponent(root).hasPrefix("nucleic-tests-6ik3-") else { return }
        try? FileManager.default.removeItem(atPath: root)
    }
}
#endif
