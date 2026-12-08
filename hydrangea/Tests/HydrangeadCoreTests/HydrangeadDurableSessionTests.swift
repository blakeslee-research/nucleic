import Foundation
import HydrangeaNode
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import HydrangeaWorkspaceRuntime
import HydrangeadControl
import Testing

@testable import HydrangeadCore

#if canImport(Glibc)
import Glibc
#endif

/// D1 slice 5: a stored provider key reaches a cold run, sessions survive a daemon restart, the
/// node lists the daemon's sessions, and a session on rung 2 runs in its container.
@Suite(.serialized) struct HydrangeadDurableSessionTests {
    typealias Fixture = (
        daemon: HydrangeadDaemon, configuration: HydrangeadConfiguration, root: String
    )

    static func fixture(
        agents: FakeAgents.Directory, script: String = FakeAgents.codexExec,
        configure: (inout HydrangeadConfiguration) -> Void = { _ in }
    ) throws -> Fixture {
        let codex = try agents.install("codex", script: script)
        return HydrangeadSessionTests.daemon(
            agents: agents, executables: ["codexExec": codex], configure: configure)
    }

    static func texts(_ events: [ControlSessionEvent]) -> [String] {
        events.compactMap { entry in
            if case .assistantText(let chunk) = entry.event.kind { return chunk.text }
            return nil
        }
    }

    // MARK: Credentials into a cold run

    // MARK: The session store

    @Test("the store keeps a session and the latest events, trims the file, skips a torn line and names files safely")
    func storeRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hyd-store-\(UUID().uuidString.prefix(8).lowercased())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HydrangeadSessionStore(directory: directory, backlog: 3, onFailure: { _ in })
        // An id can never name a path.
        let awkward = SessionID(rawValue: "../etc/passwd")
        #expect(HydrangeadSessionStore.fileStem(awkward) == "%2E%2E%2Fetc%2Fpasswd")
        let id = SessionID(rawValue: "S-store")
        let started = Date(timeIntervalSince1970: 1_700_000_000.25)
        let session = HydrangeadStoredSession(
            sessionID: id, backend: .codexExec, worktree: "/w", model: "m", effort: "high",
            title: "hello", nativeSessionID: "native-1", startedAt: started)
        store.save(session)
        store.save(
            HydrangeadStoredSession(
                sessionID: awkward, backend: .grok, worktree: "/x", startedAt: started.addingTimeInterval(1)))
        for cursor in 1...10 {
            store.append(
                ControlSessionEvent(
                    cursor: UInt64(cursor),
                    event: AgentEvent(
                        sessionID: id, seq: UInt64(cursor), at: started, backend: .codexExec,
                        nativeType: nil, kind: .assistantText(
                            TextChunk(messageID: "m\(cursor)", text: "t\(cursor)", isPartial: false)))),
                for: id)
        }
        // Nothing is trimmed: the file holds all ten.
        let lines = try String(contentsOf: store.eventsURL(id), encoding: .utf8)
            .split(separator: "\n")
        #expect(lines.count == 10)
        // A crash cut the last line short.
        let handle = try FileHandle(forWritingTo: store.eventsURL(id))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"cursor":11,"event":{"sess"#.utf8))
        try handle.close()

        let loaded = store.load()
        #expect(loaded.map(\.session.sessionID) == [id, awkward])
        let first = try #require(loaded.first)
        #expect(first.session == session)
        #expect(first.events.map(\.cursor) == [8, 9, 10], "the newest three events, in order")
        #expect(first.lastCursor == 10)
        // The torn record is gone from the file; the whole transcript stays and is served from disk.
        let again = HydrangeadSessionStore(directory: directory, backlog: 3, onFailure: { _ in })
        #expect(again.load().first?.events.map(\.cursor) == [8, 9, 10])
        #expect(try String(contentsOf: store.eventsURL(id), encoding: .utf8).split(separator: "\n").count == 10)
        #expect(again.events(id, after: 0, limit: 100).map(\.cursor) == Array(1...10))
        #expect(again.events(id, after: 4, limit: 3).map(\.cursor) == [5, 6, 7])
        // Private to the daemon.
        let mode = try FileManager.default.attributesOfItem(atPath: store.recordURL(id).path)[.posixPermissions]
            as? Int
        #expect(mode == 0o600)
        let directoryMode = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions]
            as? Int
        #expect(directoryMode == 0o700)
        store.remove(id)
        #expect(again.load().map(\.session.sessionID) == [awkward])
    }

    static func event(_ id: SessionID, _ cursor: Int) -> ControlSessionEvent {
        ControlSessionEvent(
            cursor: UInt64(cursor),
            event: AgentEvent(
                sessionID: id, seq: UInt64(cursor), at: Date(timeIntervalSince1970: 1_700_000_000),
                backend: .codexExec, nativeType: nil,
                kind: .assistantText(
                    TextChunk(messageID: "m\(cursor)", text: "t\(cursor)", isPartial: false))))
    }

    static func scratch() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("hyd-store-\(UUID().uuidString.prefix(8).lowercased())")
    }

    // MARK: Full transcript

    @Test("a record a crash cut short is dropped on load with a log line, and later appends and reads are clean")
    func partialTailIsRepaired() throws {
        let directory = Self.scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = SessionID(rawValue: "S-torn")
        final class Log: @unchecked Sendable {
            let lock = NSLock()
            var lines: [String] = []
        }
        let log = Log()
        let make = {
            HydrangeadSessionStore(
                directory: directory, backlog: 8,
                onFailure: { message in log.lock.withLock { log.lines.append(message) } })
        }
        let store = make()
        store.save(
            HydrangeadStoredSession(sessionID: id, backend: .codexExec, worktree: "/w", startedAt: Date()))
        for cursor in 1...5 { store.append(Self.event(id, cursor), for: id) }
        let handle = try FileHandle(forWritingTo: store.eventsURL(id))
        try handle.seekToEnd()
        // Half of a sixth record, and no newline.
        let torn = try ProtocolJSON.encode(Self.event(id, 6))
        try handle.write(contentsOf: torn.prefix(torn.count / 2))
        try handle.close()
        let sizeBefore = try #require(
            try FileManager.default.attributesOfItem(atPath: store.eventsURL(id).path)[.size] as? NSNumber)

        let restarted = make()
        let loaded = try #require(restarted.load().first)
        #expect(loaded.events.map(\.cursor) == [1, 2, 3, 4, 5])
        #expect(loaded.lastCursor == 5)
        let sizeAfter = try #require(
            try FileManager.default.attributesOfItem(atPath: store.eventsURL(id).path)[.size] as? NSNumber)
        #expect(sizeAfter.intValue < sizeBefore.intValue, "the torn tail was cut off")
        #expect(log.lock.withLock { log.lines.contains { $0.contains("partial last record") } })
        // The next append lands on a clean line, and everything reads back whole.
        restarted.append(Self.event(id, 6), for: id)
        restarted.append(Self.event(id, 7), for: id)
        #expect(restarted.events(id, after: 0, limit: 100).map(\.cursor) == Array(1...7))
        #expect(make().load().first?.events.map(\.cursor) == Array(1...7))
        #expect(
            try String(contentsOf: store.eventsURL(id), encoding: .utf8).split(separator: "\n").count == 7)
    }

    // MARK: Restart

    @Test("a daemon restart keeps the session resumable with its events, and the next input resumes the provider's session")
    func restartInProcess() async throws {
        let agents = try FakeAgents.Directory()
        let (first, configuration, root) = try Self.fixture(agents: agents)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await first.start()
        let id = SessionID(rawValue: "S-durable")
        _ = try await first.sessionController.start(
            ControlSessionStart(
                sessionID: id, backend: .codexExec, input: AgentInput(text: "first"),
                workdir: agents.url.path, model: "gpt-fake"))
        let before = try await first.sessionController.readRuns(id, runs: 1)
        let startedAt = try #require(await first.sessionController.list().first).startedAt
        await first.stop()
        // The daemon went down under the session: it is resumable, not finished.
        #expect(await first.sessionController.list().map(\.state) == [.resumable])

        // Restart: a new daemon over the same state directory.
        let second = HydrangeadDaemon(configuration: configuration)
        try await second.start()
        defer { Task { await second.stop() } }
        let controller = second.sessionController
        let listed = await controller.list()
        #expect(listed.map(\.sessionID) == [id])
        #expect(listed.map(\.state) == [.resumable])
        #expect(listed.first?.startedAt == startedAt)
        #expect(await second.sessions.activeCount == 1)
        // The events from before the restart, under the cursors they had.
        let page = try await controller.events(ControlSessionEventsRequest(sessionID: id))
        #expect(page.events == before)
        #expect(!page.finished && page.missed == nil)

        // The next input resumes the provider's session (with the model the session was started
        // with) and its events continue the cursors.
        try await controller.send(id, AgentInput(text: "second"))
        #expect(await controller.list().map(\.state) == [.running])
        let after = try await controller.readRuns(id, runs: 2)
        #expect(after.map(\.cursor) == Array(1...UInt64(after.count)))
        #expect(Array(after.prefix(before.count)) == before)
        #expect(Self.texts(after) == ["pong 1", "pong 2"])
        let lines = agents.read("args.log").split(separator: "\n").map(String.init)
        #expect(lines.count == 2)
        #expect(!lines[0].contains("resume"))
        #expect(lines[1].contains("resume thread-fake-1") && lines[1].contains("second"))
        #expect(lines[1].contains("-m gpt-fake"))

        // Stopping finishes it for good, and that survives another restart.
        #expect(await controller.stop(id))
        await second.stop()
        let third = HydrangeadDaemon(configuration: configuration)
        try await third.start()
        defer { Task { await third.stop() } }
        #expect(await third.sessionController.list().map(\.state) == [.finished])
        let last = try await third.sessionController.events(
            ControlSessionEventsRequest(sessionID: id))
        #expect(last.finished && last.events.map(\.cursor) == after.map(\.cursor))
        do {
            try await third.sessionController.send(id, AgentInput(text: "gone"))
            Issue.record("input to a stopped session succeeded")
        } catch let error as ControlError {
            #expect(error.code == .unknownSession)
        }
    }

    @Test("a record a crash left behind (no stop, no shutdown) comes back resumable and resumes its native session")
    func crashLeftover() async throws {
        let agents = try FakeAgents.Directory()
        let (daemon, configuration, root) = try Self.fixture(agents: agents)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let id = SessionID(rawValue: "S-crashed")
        let store = HydrangeadSessionStore(
            directory: configuration.sessionsDirectory, backlog: configuration.sessions.eventBacklog)
        store.save(
            HydrangeadStoredSession(
                sessionID: id, backend: .codexExec, worktree: agents.url.path,
                nativeSessionID: "native-from-before", startedAt: Date(timeIntervalSince1970: 1_700_000_000)))
        store.append(
            ControlSessionEvent(
                cursor: 41,
                event: AgentEvent(
                    sessionID: id, seq: 7, at: Date(timeIntervalSince1970: 1_700_000_001),
                    backend: .codexExec, nativeType: nil,
                    kind: .assistantText(
                        TextChunk(messageID: "m1", text: "before the crash", isPartial: false)))),
            for: id)
        // A record for a backend this build no longer serves, and a corrupt file.
        store.save(
            HydrangeadStoredSession(
                sessionID: SessionID(rawValue: "S-gone"), backend: .grok, worktree: agents.url.path,
                startedAt: Date(timeIntervalSince1970: 1_700_000_100)))
        try Data("not json".utf8).write(
            to: configuration.sessionsDirectory.appendingPathComponent("junk.session.json"))

        try await daemon.start()
        defer { Task { await daemon.stop() } }
        let controller = daemon.sessionController
        #expect(await controller.list().map(\.state) == [.resumable, .resumable])
        let page = try await controller.events(ControlSessionEventsRequest(sessionID: id))
        #expect(page.events.map(\.cursor) == [41])
        try await controller.send(id, AgentInput(text: "carry on"))
        let after = try await controller.readRuns(id, runs: 1)
        #expect(after.first?.cursor == 41, "the cursors continue past the stored ones")
        #expect(after.dropFirst().first?.cursor == 42)
        let line = try #require(agents.read("args.log").split(separator: "\n").first)
        #expect(line.contains("resume native-from-before"))
        _ = await controller.stop(id)
    }

    // MARK: The node's view

    // MARK: Container placement

}

#if os(Linux)
extension HydrangeadDurableSessionTests {
}
#endif
