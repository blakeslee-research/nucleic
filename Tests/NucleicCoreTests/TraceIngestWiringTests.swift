import Foundation
import HydrangeaCore
import HydrangeaNode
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

    @Test func theShellLogHandsEveryBatchToItsObserver() {
        let log = HydrashellEventLog()
        var heard: [(SessionID, Int, HydrashellEnvironment?)] = []
        log.shellBatchObserver = { sessionID, calls, environment, _ in
            heard.append((sessionID, calls.count, environment))
        }
        log.record(
            sessionID: session,
            calls: [
                .init(kind: .cd(from: "/", to: "/wt"), sessionID: session.rawValue),
                .init(
                    kind: .exec(argv: ["ls"], cwd: "/wt", exitCode: 0, durationMs: 3, pipeline: nil),
                    sessionID: session.rawValue),
            ],
            environment: .host, at: at)
        #expect(heard.count == 1)
        #expect(heard.first?.0 == session && heard.first?.1 == 2 && heard.first?.2 == .host)
        // The ring is unchanged by the observer.
        #expect(log.events(for: session).count == 2)
    }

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

    @Test func appScopedOriginsHaveNoTrace() {
        let calls: [MCPApprovalServer.ShellReportCall] = [
            .init(kind: .cd(from: "/", to: "/p"), sessionID: nil),
        ]
        #expect(AppStore.hydrangeaTraceShellObservation(
            sessionID: SessionID(rawValue: "buildrun:p"), calls: calls,
            environment: .app(origin: "buildrun:p", label: "Build & Run"), at: at) == nil)
        #expect(AppStore.hydrangeaTraceEnvironment(.macVM(name: "vm"))
            == HydrangeaTraceEnvironmentRef(.macVM, id: "mac-vm:vm"))
    }

    // MARK: Gate

    @Test func gateKindsMapToKernelRecordTypes() {
        #expect(AppStore.hydrangeaTraceRecordType(.exec) == .known(.exec))
        #expect(AppStore.hydrangeaTraceRecordType(.write) == .known(.write))
        #expect(AppStore.hydrangeaTraceRecordType(.credentialRead) == .known(.read))
        #expect(AppStore.hydrangeaTraceRecordType(.connect) == .known(.connect))
        #expect(AppStore.hydrangeaTraceRecordType(.mount) == .known(.mount))
        #expect(AppStore.hydrangeaTraceMs(at) == 1_790_000_000_000)
    }

    @Test func theSinksShedCountIsReportedOncePerIncrease() {
        _ = HydrangeaGateTraceFeed.takeShed(total: 10)
        #expect(HydrangeaGateTraceFeed.takeShed(total: 10) == 0)
        #expect(HydrangeaGateTraceFeed.takeShed(total: 13) == 3)
    }

    // MARK: Flag

    @Test func theTraceIsOffUnlessOptedIn() throws {
        let suite = "trace-wiring-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(!AppStore.hydrangeaTraceEnabled(defaults))
        defaults.set(true, forKey: AppStore.hydrangeaTraceEnabledKey)
        #expect(AppStore.hydrangeaTraceEnabled(defaults))
    }

    // MARK: Legacy rows

    @Test func theLegacyReaderIsWatermarkedAndExcludesAppScopedOrigins() async throws {
        let db = try GRDBMetadataStore(path: nil)
        let log = HydrashellEventLog(store: db, launchID: "run-1")
        for to in ["/a", "/b", "/c"] {
            log.record(sessionID: session, call: .init(kind: .cd(from: "/", to: to), sessionID: session.rawValue))
        }
        log.record(
            sessionID: SessionID(rawValue: "buildrun:p"),
            calls: [.init(kind: .cd(from: "/", to: "/p"), sessionID: nil)],
            environment: .app(origin: "buildrun:p", label: "Build & Run"))
        await log.flush()

        #expect(try await db.hydrashellLegacySessionIDs() == [session.rawValue])
        #expect(try await db.hydrashellLegacyMaxRowID() == 4)
        let all = try await db.hydrashellLegacyRows(sessionID: session.rawValue, afterRowID: 0, limit: 10)
        #expect(all.map(\.id) == [1, 2, 3])
        #expect(all.allSatisfy { $0.launchID == "run-1" && $0.envKind == "agent" })
        #expect(all.first?.details.contains("directory") == true)
        let page = try await db.hydrashellLegacyRows(sessionID: session.rawValue, afterRowID: 1, limit: 1)
        #expect(page.map(\.id) == [2])
        #expect(try await db.hydrashellLegacyRows(sessionID: "buildrun:p", afterRowID: 0, limit: 10).isEmpty)
        #expect(db.hydrashellLegacyFingerprint().hasPrefix("nash_event.v35@"))
    }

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
}
