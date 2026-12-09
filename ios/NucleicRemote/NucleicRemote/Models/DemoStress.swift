#if DEBUG || NUCLEIC_STRESS_HARNESS
import Foundation
import Combine
import HydrangeaProtocol

/// A load generator for profiling the app without a Mac (DEBUG builds, or any build compiled with
/// `-D NUCLEIC_STRESS_HARNESS`; never in a shipping build). It registers one socketless
/// `HostConnection` and feeds synthetic host events through `HostConnection.handle` — the same
/// entry point a live `SyncClient` stream uses — so the seq dedup, the per-host session list, the
/// open-transcript coalescing, the aggregate rebuild and every view observing `RemoteStore` see
/// the traffic a busy Mac produces. What it skips: the socket, Noise and JSON decoding (all off
/// the main actor on a real device).
///
/// Launch flags (environment; `SIMCTL_CHILD_` prefix through `simctl launch`):
/// - `NUCLEIC_STRESS=1` turns it on (instead of pairing / demo data).
/// - `NUCLEIC_STRESS_SESSIONS` sessions in the list (default 40), plus 3 Orchestra workers per
///   streaming session.
/// - `NUCLEIC_STRESS_STREAMING` sessions streaming at once (default 4).
/// - `NUCLEIC_STRESS_RATE` events per second per streaming session (default 30): mostly
///   assistant text deltas, with tool calls (large outputs), subagent spawns and usage rows.
/// - `NUCLEIC_STRESS_SUMMARY_RATE` session-summary pushes per second per streaming session
///   (default = the event rate: the Mac sends one `sessionUpdated` per ingested batch).
/// - `NUCLEIC_STRESS_ROWS` approximate transcript rows preloaded into each streaming session's
///   history (default 300; try 500 / 2000 / 10000).
/// - `NUCLEIC_STRESS_OPEN=1` opens the first streaming chat after launch (through `route(to:)`).
/// - `NUCLEIC_STRESS_SWITCH=<seconds>` re-routes to the next streaming chat every N seconds.
/// - `NUCLEIC_STRESS_APPROVALS=1` raises (and later resolves) an approval every ~20 s.
/// - `NUCLEIC_STRESS_START=<seconds>` delay before streaming starts (default 3), so the idle
///   baseline lands in the first report.
/// - `NUCLEIC_STRESS_NOCOALESCE=1` turns off the host-update coalescing (A/B in one build).
/// - `NUCLEIC_STRESS_NOWINDOW=1` renders the whole transcript instead of the row window.
///
/// Every 5 s it appends one line to `tmp/stress.log` in the app container (and stdout):
/// main-thread ping latency (max, p99, pings over 100 / 250 ms), `RemoteStore` and
/// `NavigationModel` change notifications, events injected, transcript size and the process
/// memory footprint. See ios/NucleicRemote/README.md, "Stress harness".
@MainActor
enum DemoStress {
    static let env = ProcessInfo.processInfo.environment
    static var isEnabled: Bool { env["NUCLEIC_STRESS"] == "1" }
    /// `NUCLEIC_STRESS_NOCOALESCE=1`: apply every host update at once (the pre-fix behaviour),
    /// for an A/B measurement of `RemoteStore.hostDidUpdate`'s coalescing in one build.
    static var disablesHostCoalescing: Bool { isEnabled && env["NUCLEIC_STRESS_NOCOALESCE"] == "1" }
    /// `NUCLEIC_STRESS_NOWINDOW=1`: lay out the whole transcript (the pre-fix behaviour) instead
    /// of `TranscriptList.rowPage` rows, for an A/B measurement in one build.
    static var disablesTranscriptWindow: Bool { isEnabled && env["NUCLEIC_STRESS_NOWINDOW"] == "1" }

    private static func int(_ key: String, _ fallback: Int) -> Int {
        env[key].flatMap(Int.init) ?? fallback
    }

    private static var driver: Driver?

    static func start(store: RemoteStore) {
        guard driver == nil else { return }
        let d = Driver(store: store)
        driver = d
        d.run()
    }

    // MARK: - Driver

    @MainActor
    private final class Driver {
        let store: RemoteStore
        let conn: HostConnection
        let sessionCount = DemoStress.int("NUCLEIC_STRESS_SESSIONS", 40)
        let streamingCount = DemoStress.int("NUCLEIC_STRESS_STREAMING", 4)
        let rate = max(1, DemoStress.int("NUCLEIC_STRESS_RATE", 30))
        lazy var summaryRate = max(0, DemoStress.int("NUCLEIC_STRESS_SUMMARY_RATE", rate))
        let historyRows = DemoStress.int("NUCLEIC_STRESS_ROWS", 300)
        let startDelay = DemoStress.int("NUCLEIC_STRESS_START", 3)

        var summaries: [WireSessionSummary] = []
        var seq: [SessionID: UInt64] = [:]
        var streams: [SessionID: Stream] = [:]
        var history: [SessionID: [AgentEvent]] = [:]
        var lastOpen: SessionID?
        var injected = 0
        var storeChanges = 0
        var navChanges = 0
        var cancellables: Set<AnyCancellable> = []
        let probe = MainThreadProbe()

        init(store: RemoteStore) {
            self.store = store
            conn = store.stressAttachHost(id: "stress-host-0000", name: "Stress Mac")
        }

        var streamingIDs: [SessionID] { (0..<min(streamingCount, sessionCount)).map { Self.id($0) } }
        static func id(_ i: Int) -> SessionID { SessionID(rawValue: "s\(i)") }

        func run() {
            store.objectWillChange.sink { [weak self] _ in self?.storeChanges += 1 }.store(in: &cancellables)
            NavigationModel.shared.objectWillChange.sink { [weak self] _ in self?.navChanges += 1 }
                .store(in: &cancellables)
            seedSessions()
            Task { await conn.stressInject(.sessionList(summaries)) }
            probe.start()
            Task { await report() }
            Task { await watchOpen() }
            Task {
                try? await Task.sleep(for: .seconds(startDelay))
                await stream()
            }
            if DemoStress.env["NUCLEIC_STRESS_OPEN"] == "1", let first = streamingIDs.first {
                Task {
                    try? await Task.sleep(for: .seconds(1))
                    store.route(to: first)
                }
            }
            if let every = DemoStress.env["NUCLEIC_STRESS_SWITCH"].flatMap(Double.init), every > 0 {
                Task {
                    var i = 0
                    while true {
                        try? await Task.sleep(for: .seconds(every))
                        i += 1
                        store.route(to: streamingIDs[i % max(1, streamingIDs.count)])
                    }
                }
            }
            if DemoStress.env["NUCLEIC_STRESS_APPROVALS"] == "1" { Task { await approvals() } }
        }

        // MARK: Sessions

        func seedSessions() {
            let projects = ["nucleic", "renderer", "website", "icarus", "ivy"]
            let now = Date()
            for i in 0..<sessionCount {
                let id = Self.id(i)
                let streaming = i < streamingCount
                let rows = streaming ? historyRows : 0
                let events = streaming ? Self.makeHistory(id, rows: rows) : []
                history[id] = events
                seq[id] = events.last?.seq ?? UInt64(10 + i)
                summaries.append(summary(
                    id, project: projects[i % projects.count],
                    title: "Stress chat \(i): refactor the \(projects[i % projects.count]) pipeline and verify the build end to end",
                    status: streaming ? .running : (i % 5 == 1 ? .awaitingInput : .finished),
                    disposition: streaming ? nil : .completed,
                    diff: DiffStat(filesChanged: 3 + i % 40, added: 120 * (i + 1), removed: 17 * i),
                    updatedAt: now.addingTimeInterval(-Double(i) * 900)))
                if streaming {
                    for w in 0..<3 {
                        let wid = SessionID(rawValue: "s\(i)-w\(w)")
                        seq[wid] = 1
                        summaries.append(summary(
                            wid, project: projects[i % projects.count], title: "Worker \(w) of chat \(i)",
                            status: .running, disposition: nil,
                            diff: DiffStat(filesChanged: 2, added: 40, removed: 3), updatedAt: now,
                            parent: id))
                    }
                }
            }
        }

        func summary(
            _ id: SessionID, project: String, title: String, status: SessionStatus,
            disposition: TurnDisposition?, diff: DiffStat?, updatedAt: Date,
            pendingApprovals: Int = 0, parent: SessionID? = nil
        ) -> WireSessionSummary {
            WireSessionSummary(
                sessionID: id, projectID: project, projectName: project, backend: .claudeCode,
                status: status, disposition: disposition, title: title,
                branch: "nucleic/\(id.rawValue)", lastSeq: seq[id] ?? 0, diffStat: diff,
                pendingApprovalCount: pendingApprovals, model: "claude-opus-5-5", effort: "high",
                auto: id.rawValue.hasSuffix("1"), updatedAt: updatedAt, lastUserMessageAt: updatedAt,
                workerParentSessionID: parent, workerRootSessionID: parent)
        }

        /// Re-publish session `id` with its current seq, ticking diff counts (as the Mac does on
        /// every ingested batch).
        func pushSummary(_ id: SessionID, status: SessionStatus? = nil, pendingApprovals: Int? = nil) async {
            guard let i = summaries.firstIndex(where: { $0.sessionID == id }) else { return }
            let old = summaries[i]
            let d = old.diffStat ?? DiffStat(filesChanged: 0, added: 0, removed: 0)
            let new = WireSessionSummary(
                sessionID: id, projectID: old.projectID, projectName: old.projectName,
                backend: old.backend, status: status ?? old.status,
                disposition: (status ?? old.status) == .running ? nil : .completed,
                title: old.title, branch: old.branch, lastSeq: seq[id] ?? old.lastSeq,
                diffStat: DiffStat(filesChanged: d.filesChanged, added: d.added + Int.random(in: 0...3),
                                   removed: d.removed + Int.random(in: 0...1)),
                pendingApprovalCount: pendingApprovals ?? old.pendingApprovalCount,
                model: old.model, effort: old.effort, auto: old.auto, updatedAt: Date(),
                lastUserMessageAt: old.lastUserMessageAt,
                workerParentSessionID: old.workerParentSessionID,
                workerRootSessionID: old.workerRootSessionID)
            summaries[i] = new
            injected += 1
            await conn.stressInject(.sessionUpdated(new))
        }

        // MARK: Transcript content

        struct Stream {
            var turn = 0
            var step = 0
            var messageID = UUID().uuidString
        }

        static let words = ("The middleware now checks the bearer token before it touches the session store, " +
            "so a blank header fails fast. I also moved `requireSession` into its own module and added " +
            "**tests** for the empty, malformed and expired cases; the suite is green locally.")
            .split(separator: " ").map(String.init)

        static let codeBlock = """
            ```swift
            func requireSession(_ request: Request) throws -> Session {
                guard let header = request.headers["Authorization"], header.hasPrefix("Bearer ") else {
                    throw AuthError.missingToken
                }
                let token = header.dropFirst("Bearer ".count)
                return try store.session(for: String(token))
            }
            ```
            """

        static func longMarkdown(_ n: Int) -> String {
            "## Step \(n)\n\n" + words.joined(separator: " ") + "\n\n- first point about `auth`\n- second point, " +
                "**bold** and _italic_\n- third point with a [link](https://example.com)\n\n" + codeBlock +
                "\n\n" + words.shuffled().joined(separator: " ")
        }

        static func bigOutput(_ lines: Int) -> String {
            (0..<lines).map { "PASS  src/module\($0 % 97)/feature.test.ts  (\($0 % 13) ms)  expect(result).toEqual(expected)" }
                .joined(separator: "\n")
        }

        static func event(_ id: SessionID, _ seq: UInt64, _ kind: AgentEvent.Kind) -> AgentEvent {
            AgentEvent(sessionID: id, seq: seq, at: Date(), backend: .claudeCode, nativeType: nil, kind: kind)
        }

        /// ~3 rows per turn: user text, an assistant answer (long Markdown with a code block), and
        /// a tool block (Edit + Bash with a large output), every 5th turn a subagent spawn.
        static func makeHistory(_ id: SessionID, rows: Int) -> [AgentEvent] {
            var out: [AgentEvent] = []
            var s: UInt64 = 0
            func add(_ k: AgentEvent.Kind) { s += 1; out.append(event(id, s, k)) }
            add(.sessionStarted(SessionStarted(backendSessionID: "stress", model: "claude-opus-5-5",
                                               cwd: "~/code/nucleic", toolNames: [])))
            for t in 0..<max(1, rows / 3) {
                add(.userText(TextChunk(messageID: "u\(t)", text: "Please continue with step \(t) and run the tests.", isPartial: false)))
                add(.assistantText(TextChunk(messageID: "a\(t)", text: longMarkdown(t), isPartial: false)))
                let tool = "t\(t)"
                add(.toolCallStarted(ToolCall(toolCallID: tool + "e", name: "Edit", input: ["file_path": .string("src/auth/m\(t).ts")])))
                add(.toolCallCompleted(ToolCall(toolCallID: tool + "e", name: "Edit", input: ["file_path": .string("src/auth/m\(t).ts")])))
                add(.toolResult(ToolResult(toolCallID: tool + "e", content: "Applied 3 edits", isError: false)))
                add(.toolCallStarted(ToolCall(toolCallID: tool + "b", name: "Bash", input: ["command": "npm test -- --runInBand"])))
                add(.toolCallCompleted(ToolCall(toolCallID: tool + "b", name: "Bash", input: ["command": "npm test -- --runInBand"])))
                add(.toolResult(ToolResult(toolCallID: tool + "b", content: .string(bigOutput(60)), isError: false)))
                if t % 5 == 4 {
                    add(.toolCallStarted(ToolCall(toolCallID: tool + "k", name: "Task", input: ["description": .string("Audit callers"), "prompt": .string("Find every caller.")])))
                    add(.toolResult(ToolResult(toolCallID: tool + "k", content: "Checked 7 files.", isError: false)))
                }
                add(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            }
            return out
        }

        /// The next live event for a streaming session: 40 small text deltas, then a tool call
        /// trio with a large output, a usage row and (every third turn) a subagent spawn.
        func nextKind(_ id: SessionID) -> AgentEvent.Kind {
            var st = streams[id] ?? Stream()
            defer { streams[id] = st }
            st.step += 1
            let tool = "live-\(id.rawValue)-\(st.turn)"
            switch st.step {
            case 1...40:
                let chunk = Self.words[(st.step * 3) % Self.words.count] + " " + Self.words[(st.step * 7) % Self.words.count] +
                    (st.step % 13 == 0 ? "\n\n" + Self.codeBlock + "\n\n" : " ")
                return .assistantText(TextChunk(messageID: st.messageID, text: chunk, isPartial: true))
            case 41: return .toolCallStarted(ToolCall(toolCallID: tool, name: "Bash", input: ["command": "swift build -c release"]))
            case 42: return .toolCallCompleted(ToolCall(toolCallID: tool, name: "Bash", input: ["command": "swift build -c release"]))
            case 43: return .toolResult(ToolResult(toolCallID: tool, content: .string(Self.bigOutput(200)), isError: false))
            case 44 where st.turn % 3 == 0:
                return .toolCallStarted(ToolCall(toolCallID: tool + "k", name: "Task",
                                                 input: ["description": .string("Check the other callers"), "prompt": .string("Audit.")]))
            case 45 where st.turn % 3 == 0:
                return .toolResult(ToolResult(toolCallID: tool + "k", content: "Checked 9 files.", isError: false))
            default:
                st.step = 0
                st.turn += 1
                st.messageID = UUID().uuidString
                return .usage(Usage(inputTokens: 80_000, outputTokens: 2_000, costUSD: 0.04, contextInputTokens: 80_000))
            }
        }

        // MARK: Loops

        /// Ticks produced on a background clock but not yet applied on the main actor: the
        /// analogue of `SyncClient`'s event stream, which buffers without bound while the main
        /// actor is busy (each pending frame there holds a decoded message).
        nonisolated(unsafe) static var produced = 0
        var consumed = 0

        func stream() async {
            let interval = 1.0 / Double(rate)
            let summaryEvery = summaryRate > 0 ? max(1, rate / summaryRate) : Int.max
            // A wall-clock producer independent of the main actor, feeding an unbounded stream
            // that the main actor drains — so when applying falls behind, the backlog grows the
            // way it would behind a real socket instead of the generator slowing down.
            let (ticks, continuation) = AsyncStream<Int>.makeStream()
            Task.detached(priority: .userInitiated) {
                var tick = 0
                let start = ContinuousClock.now
                while true {
                    tick += 1
                    try? await Task.sleep(until: start + .seconds(interval * Double(tick)))
                    DemoStress.Driver.produced = tick
                    continuation.yield(tick)
                }
            }
            for await tick in ticks {
                consumed = tick
                for id in streamingIDs {
                    let next = (seq[id] ?? 0) + 1
                    seq[id] = next
                    let e = Self.event(id, next, nextKind(id))
                    injected += 1
                    // Like the Mac: events go only to a subscriber of that chat (HostConnection
                    // drops a batch for any other session), the summary to everyone.
                    await conn.stressInject(.events(EventBatch(sessionID: id, events: [e])))
                    if tick % summaryEvery == 0 { await pushSummary(id) }
                }
            }
        }

        /// Answer a chat open the way the Mac answers its subscribe: the history (here as one
        /// events batch through the same path, so it is merged and coalesced like live traffic).
        func watchOpen() async {
            while true {
                try? await Task.sleep(for: .milliseconds(100))
                let open = store.openSessionID
                guard open != lastOpen else { continue }
                lastOpen = open
                if let open, let events = history[open], !events.isEmpty {
                    await conn.stressInject(.events(EventBatch(sessionID: open, events: events)))
                }
            }
        }

        func approvals() async {
            var n = 0
            while true {
                try? await Task.sleep(for: .seconds(20))
                guard let id = streamingIDs.randomElement() else { continue }
                n += 1
                let approval = ApprovalID(rawValue: "stress-appr-\(n)")
                let req = ApprovalRequest(
                    id: approval, sessionID: id, toolCallID: "appr-\(n)", toolName: "Bash",
                    input: ["command": "npm run deploy"], title: "Run npm run deploy",
                    risk: .execute, createdAt: Date())
                await conn.stressInject(.approvalRequested(req))
                await pushSummary(id, status: .awaitingApproval, pendingApprovals: 1)
                try? await Task.sleep(for: .seconds(6))
                await conn.stressInject(.approvalResolved(ApprovalResolved(
                    id: approval, decision: .allow(), decidedBy: "stress", decidedAt: Date())))
                await pushSummary(id, status: .running, pendingApprovals: 0)
            }
        }

        // MARK: Report

        func report() async {
            let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("stress.log")
            try? Data().write(to: url)
            let header = "STRESS start sessions=\(sessionCount) streaming=\(streamingCount) rate=\(rate)/s " +
                "summaryRate=\(summaryRate)/s rows=\(historyRows)"
            write(header, to: url)
            var lastInjected = 0, lastStore = 0, lastNav = 0
            var t = 0
            while true {
                try? await Task.sleep(for: .seconds(5))
                t += 5
                let p = probe.drain()
                let line = String(
                    format: "STRESS t=%3ds inj/s=%5.0f store/s=%5.0f nav/s=%4.0f main max=%6.0fms p99=%5.0fms >100ms=%3d >250ms=%3d pings=%4d backlog=%5d open=%@ events=%6d mem=%5.0fMB",
                    t, Double(injected - lastInjected) / 5, Double(storeChanges - lastStore) / 5,
                    Double(navChanges - lastNav) / 5, p.max * 1000, p.p99 * 1000, p.over100, p.over250, p.count,
                    max(0, Self.produced - consumed),
                    store.openSessionID?.rawValue ?? "-", store.openEvents.count, Self.footprintMB())
                lastInjected = injected; lastStore = storeChanges; lastNav = navChanges
                write(line, to: url)
            }
        }

        func write(_ line: String, to url: URL) {
            print(line)
            fflush(stdout)
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile()
                h.write(Data((line + "\n").utf8))
                try? h.close()
            }
        }

        static func footprintMB() -> Double {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            let kr = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
        }
    }
}

/// Pings the main queue every 20 ms from a background thread and records how long each ping
/// waited — a direct reading of main-thread stalls (a 2 s hang shows as one ~2000 ms ping).
final class MainThreadProbe: @unchecked Sendable {
    struct Window { var max: Double; var p99: Double; var over100: Int; var over250: Int; var count: Int }
    private let lock = NSLock()
    private var samples: [Double] = []

    func start() {
        let thread = Thread { [self] in
            while true {
                let t0 = CFAbsoluteTimeGetCurrent()
                let done = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { done.signal() }
                done.wait()
                let latency = CFAbsoluteTimeGetCurrent() - t0
                lock.lock(); samples.append(latency); lock.unlock()
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func drain() -> Window {
        lock.lock(); let s = samples.sorted(); samples.removeAll(); lock.unlock()
        guard !s.isEmpty else { return Window(max: 0, p99: 0, over100: 0, over250: 0, count: 0) }
        return Window(max: s.last!, p99: s[min(s.count - 1, Int(Double(s.count) * 0.99))],
                      over100: s.filter { $0 > 0.1 }.count, over250: s.filter { $0 > 0.25 }.count,
                      count: s.count)
    }
}
#endif
