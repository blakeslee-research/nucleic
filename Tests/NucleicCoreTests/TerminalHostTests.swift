#if canImport(SwiftTerm) && os(macOS)
import Foundation
import NucleicLiveViews
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// The terminal live view's host half: a chat's shells outlive their viewers, every client sees
/// the same output, and the PTY takes the size of whoever typed last
/// (docs/REMOTE_LIVE_VIEWS.md §7). These run real login shells.
@MainActor
@Suite(.serialized) struct TerminalHostTests {
    @MainActor
    private final class Received {
        var bytes: [UInt8] = []
        var text: String { String(decoding: bytes, as: UTF8.self) }
    }

    private func waitUntil(
        _ what: Comment, timeout: Duration = .seconds(15), _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("timed out waiting: \(what)")
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private let directory = FileManager.default.temporaryDirectory.path

    /// A plain zsh rather than the machine's `$SHELL`, whose startup (a prompt that queries the
    /// cursor, say) these clients, which aren't emulators, can't answer.
    private func makeHost() -> TerminalHost { TerminalHost(shell: "/bin/zsh") }

    @Test("clients share one shell, and typing makes a client the active size")
    func sharedShell() async throws {
        let host = makeHost()
        let sessionID = SessionID(rawValue: "terminal-\(UUID().uuidString)")
        defer { host.closeAll(sessionID) }

        let terminal = try host.attach(sessionID: sessionID, workingDirectory: directory)
        #expect(terminal.isRunning)
        let (a, b) = (Received(), Received())
        let first = terminal.connect(cols: 80, rows: 24) { a.bytes += $0 }
        let second = terminal.connect(cols: 100, rows: 30) { b.bytes += $0 }
        // The first client sets the size; a second one only watches.
        #expect(terminal.cols == 80)
        #expect(terminal.isActive(first))

        terminal.write(Array("echo nucleic-$((40+2))\n".utf8), from: second)
        #expect(terminal.isActive(second))
        #expect(terminal.cols == 100 && terminal.rows == 30)
        // A watcher's resize doesn't take the PTY from the typist.
        terminal.resize(first, cols: 90, rows: 20)
        #expect(terminal.cols == 100)

        try await waitUntil("both clients see the echo") {
            a.text.contains("nucleic-42") && b.text.contains("nucleic-42")
        }
        #expect(String(decoding: terminal.replay(), as: UTF8.self).contains("nucleic-42"))
        #expect(terminal.replay().prefix(2) == Data(TerminalOutputRing.reset))

        // A reopened panel lands on the running shell, not a new one.
        terminal.disconnect(first)
        #expect(try host.attach(sessionID: sessionID, workingDirectory: directory) === terminal)
        #expect(host.summaries(for: sessionID).count == 1)
    }

    @Test("new shells are numbered, hung-up shells nobody watches are dropped, and the cap holds")
    func lifecycle() async throws {
        let host = makeHost()
        let sessionID = SessionID(rawValue: "terminal-\(UUID().uuidString)")
        defer { host.closeAll(sessionID) }

        let one = try host.attach(sessionID: sessionID, workingDirectory: directory)
        let two = try host.attach(sessionID: sessionID, workingDirectory: directory, new: true)
        #expect(one !== two)
        #expect(two.title == "Terminal 2")
        #expect(host.summaries(for: sessionID).map(\.id) == [one.id, two.id])

        // Watched when it ends: it stays listed, exited, so the watcher can read it.
        let watcher = two.connect(cols: 80, rows: 24) { _ in }
        two.terminate()
        #expect(!two.isRunning)
        #expect(host.summaries(for: sessionID).count == 2)
        two.disconnect(watcher)
        #expect(host.summaries(for: sessionID).map(\.id) == [one.id])

        // A shell that exits on its own is heard through the process monitor.
        let client = one.connect(cols: 80, rows: 24) { _ in }
        one.write(Array("exit 3\n".utf8), from: client)
        try await waitUntil("the shell exits") { !one.isRunning }
        #expect(one.exitCode == 3)
        one.disconnect(client)
        #expect(host.summaries(for: sessionID).isEmpty)

        for _ in 0..<TerminalHost.maxPerSession {
            _ = try host.attach(sessionID: sessionID, workingDirectory: directory, new: true)
        }
        #expect(throws: TerminalHost.Failure.tooMany) {
            try host.attach(sessionID: sessionID, workingDirectory: directory, new: true)
        }
    }

    @Test("with nobody attached, the host answers the shell's cursor-position query")
    func unattendedCursorQuery() async throws {
        let host = makeHost()
        let sessionID = SessionID(rawValue: "terminal-\(UUID().uuidString)")
        defer { host.closeAll(sessionID) }

        // `read` gets the CPR the host sends back; the shell then prints what it read.
        let terminal = try host.attach(sessionID: sessionID, workingDirectory: directory)
        let watcher = terminal.connect(cols: 80, rows: 24) { _ in }
        terminal.write(
            Array("stty -echo; printf '\\033[6n'; IFS= read -rs -d R pos; echo \"got${pos#?}R\"\n".utf8),
            from: watcher)
        terminal.disconnect(watcher)
        try await waitUntil("the shell reads the host's answer") {
            String(decoding: terminal.replay(), as: UTF8.self).contains("got[1;1R")
        }
        #expect(terminal.isRunning)
    }

    @Test("closing a chat hangs up its shells")
    func closeAll() {
        let host = makeHost()
        let sessionID = SessionID(rawValue: "terminal-\(UUID().uuidString)")
        let terminal = try? host.attach(sessionID: sessionID, workingDirectory: directory)
        host.closeAll(sessionID)
        #expect(terminal?.isRunning == false)
        #expect(host.terminals(for: sessionID).isEmpty)
    }
}
#endif
