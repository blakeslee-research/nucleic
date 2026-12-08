import Foundation
import HydrangeaCore
import HydrangeaNode
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// The app's half of the C3 trace (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.7–3.8): the shell
/// log's batch observer and its mapping to `shell` observations, the gate batch mapping to `kernel`
/// observations, the trace flag, and the watermarked `nash_event` reader the node's import reads —
/// round-tripped through a real GRDB store into a node trace.
@MainActor
@Suite struct TraceIngestWiringTests {
    private let session = SessionID(rawValue: "trace-wiring")
    private let at = Date(timeIntervalSince1970: 1_790_000_000)

    // MARK: Shell

    @Test func aShellBatchBecomesOneShellObservationInTheWireShape() throws {
        let calls: [MCPApprovalServer.ShellReportCall] = [
            .init(
                kind: .exec(argv: ["touch", "a"], cwd: "/wt", exitCode: 0, durationMs: 1, pipeline: nil),
                sessionID: session.rawValue, shellID: "sh-9"),
        ]
        let observation = try #require(AppStore.hydrangeaTraceShellObservation(
            sessionID: session, calls: calls, environment: nil, at: at))
        guard case .shell(let sessionID, let environment, let events, let atMs) = observation else {
            Issue.record("expected a shell observation")
            return
        }
        #expect(sessionID == session)
        #expect(environment == HydrangeaTraceEnvironmentRef(.container, id: "agent"))
        #expect(atMs == 1_790_000_000_000)
        guard case .object(let fields)? = events.first else {
            Issue.record("expected an object")
            return
        }
        #expect(fields["kind"] == .string("exec"))
        #expect(fields["shellId"] == .string("sh-9"))
        // The batch's environment rides on the event, which is where the node's decoder reads it.
        #expect(fields["environmentKind"] == .string("agent"))
        #expect(fields["environmentId"] == .string("agent"))
    }

    // MARK: Gate

    // MARK: Flag

    // MARK: Legacy rows

    @Test func aSeededNashEventTableImportsIntoTheNodeTraceAndReadsBack() async throws {
        let db = try GRDBMetadataStore(path: nil)
        let earlier = HydrashellEventLog(store: db, launchID: "pre-c3")
        for to in ["/a", "/b"] {
            earlier.record(sessionID: session, call: .init(kind: .cd(from: "/", to: to), sessionID: session.rawValue))
        }
        earlier.record(
            sessionID: SessionID(rawValue: "buildrun:p"),
            calls: [.init(kind: .cd(from: "/", to: "/p"), sessionID: nil)],
            environment: .app(origin: "buildrun:p", label: "Build & Run"))
        await earlier.flush()

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trace-wiring-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("hydrangea", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let key = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 7, count: 32))
        let project = UUID()
        let sessionID = session
        let trace = HydrangeaNodeTrace(
            configuration: .init(enabled: true, durabilityStoreRoot: root),
            store: HydrangeaTraceStore(shardStoreRoot: root, keyProvider: { _ in key }),
            keyring: HydrangeaTraceKeyring(provider: { _ in key }),
            dependencies: .init(
                resolveSession: { id in
                    id == sessionID
                        ? .init(sessionID: id, projectUUID: project, generation: 1, worktree: "/wt")
                        : nil
                },
                ownerDeviceID: { "this-mac" },
                legacySource: HydrangeaGRDBTraceLegacySource(store: db, launchID: "now"),
                sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }))
        let summary = try #require(await trace.runLegacyImport())
        #expect(summary.imported == 2 && summary.completedSessions == [session.rawValue])
        #expect(await trace.legacyImportComplete(sessionID: session))
        let events = try await trace.storedEvents(sessionID: session)
        #expect(events.map(\.seq) == [1, 2])
        #expect(events.allSatisfy { $0.body.type == "shellActivity" && $0.generation == 0 })
        // Build & Run rows stay in nash_event only, and nash_event keeps every row (copy, not move).
        #expect(try await db.hydrashellLegacyMaxRowID() == 3)
        #expect(try await db.loadHydrashellEvents(
            sessionID: SessionID(rawValue: "buildrun:p"), excludingLaunch: "x", limit: 10).count == 1)
    }

    // MARK: Engine sink (E1)

    // MARK: Gate fields (A1)

    @Test func aRawGateEventKeepsItsSubjectCgroupGenerationAndDropCounter() {
        let raw = HydrangeaGateRawEvent(
            seq: 9, subjectID: 77, cgroupID: 4_242, dropped: 5, pid: 31,
            kind: .write, action: .wouldDeny, aux: 3, comm: "touch", path: "/wt/a")
        let event = HydrangeaGateEvent(
            raw: raw, containerID: "nucleic-ctr", session: session, at: at, generationID: "vm-1")
        #expect(event.subjectID == 77 && event.cgroupID == 4_242)
        #expect(event.generationID == "vm-1" && event.guestDropped == 5)
        #expect(event.id == "nucleic-ctr#9")
        // A raw event with no cgroup reads nil, and the old initializer's defaults are inert.
        let bare = HydrangeaGateEvent(
            raw: HydrangeaGateRawEvent(
                seq: 1, subjectID: 2, pid: 3, kind: .exec, action: .observed, comm: "sh",
                path: "/bin/sh"),
            containerID: "c", session: nil, at: at)
        #expect(bare.cgroupID == nil && bare.generationID.isEmpty && bare.guestDropped == 0)
        #expect(HydrangeaGateEvent(
            containerID: "c", sessionID: nil, kind: .exec, target: "/x", verdict: .observed,
            timestamp: at, seq: 1, pid: 2, command: "x").subjectID == 0)
    }

    // MARK: Agent events (A1)

    // MARK: Broker credential reads (A6)

    // MARK: Dual-read (A2)

    private func makeTrace(db: GRDBMetadataStore) throws -> HydrangeaNodeTrace {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trace-wiring-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("hydrangea", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let key = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 7, count: 32))
        let project = UUID()
        let sessionID = session
        return HydrangeaNodeTrace(
            configuration: .init(enabled: true, durabilityStoreRoot: root),
            store: HydrangeaTraceStore(shardStoreRoot: root, keyProvider: { _ in key }),
            keyring: HydrangeaTraceKeyring(provider: { _ in key }),
            dependencies: .init(
                resolveSession: { id in
                    id == sessionID
                        ? .init(sessionID: id, projectUUID: project, generation: 1, worktree: "/wt")
                        : nil
                },
                ownerDeviceID: { "this-mac" },
                legacySource: HydrangeaGRDBTraceLegacySource(store: db, launchID: "now"),
                sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }))
    }

    private func seed(_ db: GRDBMetadataStore) async {
        let earlier = HydrashellEventLog(store: db, launchID: "pre-c3")
        earlier.record(
            sessionID: session,
            call: .init(kind: .cd(from: "/", to: "/a"), sessionID: session.rawValue))
        earlier.record(
            sessionID: session,
            call: .init(
                kind: .exec(argv: ["git", "status"], cwd: "/a", exitCode: 1, durationMs: 40, pipeline: nil),
                sessionID: session.rawValue))
        earlier.record(
            sessionID: session,
            call: .init(
                kind: .redirect(
                    op: ">", fd: 1, target: "out.txt", bytes: 5, truncated: false, hash: "ab",
                    previewB64: Data("hello".utf8).base64EncodedString()),
                sessionID: session.rawValue))
        await earlier.flush()
    }

}

/// C3 A3: the gate's status feed reaches the trace as `environment` observations, once per change.
@Suite struct TraceIngestEnvironmentTests {
    private let a = SessionID(rawValue: "AAAAAAAA-2222-0000-0000-000000000001")

}
