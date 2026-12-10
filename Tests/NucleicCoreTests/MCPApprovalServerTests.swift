import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import HydrangeaTestSupport

@testable import NucleicCore
// The VM engine and its base pipeline (the D4+M3 move): their internal helpers under test.
@testable import HydrangeaWorkspacesDarwin

/// Exercises the in-process MCP server over real HTTP (URLSession ↔ NWListener),
/// the same path the claude CLI uses (ADAPTERS §1.2).
@Suite struct MCPApprovalServerTests {
    func post(_ body: JSONValue, port: UInt16, token: String?) async throws -> (
        status: Int, body: JSONValue?
    ) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try body.encodedData()
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        return (status, try? JSONValue(parsing: data))
    }

    /// POST to the dedicated `/command-event` route the non-git interceptor reports to.
    func postCommandEvent(_ body: JSONValue, port: UInt16, token: String?) async throws -> Int {
        var request = URLRequest(
            url: URL(string: "http://127.0.0.1:\(port)\(MCPApprovalServer.commandEventPath)")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try body.encodedData()
        let (_, response) = try await URLSession.shared.data(for: request)
        return (response as? HTTPURLResponse)?.statusCode ?? -1
    }

    /// POST to the *blocking* `/gh-gate` route, returning the status and the decision body the
    /// shim would parse.
    func postGhGate(_ body: JSONValue, port: UInt16, token: String?) async throws -> (
        status: Int, body: JSONValue?
    ) {
        var request = URLRequest(
            url: URL(string: "http://127.0.0.1:\(port)\(MCPApprovalServer.ghGatePath)")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try body.encodedData()
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? -1, try? JSONValue(parsing: data))
    }

    /// Unlike the report routes, this one is awaited and its answer decides whether anything is
    /// published — so every uncertain path has to fail *closed*.
    @Test func ghGateRouteAnswersTheShimAndFailsClosed() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        await server.registerGhGate(token: "gtok") { call in
            call.argv.first == "pr" ? .deny(reason: "not this time") : .allow
        }

        let publish = JSONValue.object([
            "argv": .array([.string("pr"), .string("comment"), .string("1"), .string("--body"), .string("hi")]),
            "cwd": .string("/repo"),
            "bodies": .array([.string("hi")]),
            "sessionId": .string("s1"),
        ])
        let denied = try await postGhGate(publish, port: port, token: "gtok")
        #expect(denied.status == 200)
        #expect(denied.body?["decision"]?.stringValue == "deny")
        #expect(denied.body?["reason"]?.stringValue == "not this time")

        let read = JSONValue.object([
            "argv": .array([.string("run"), .string("list")]),
            "cwd": .string("/repo"), "bodies": .array([]), "sessionId": .string("s1"),
        ])
        let allowed = try await postGhGate(read, port: port, token: "gtok")
        #expect(allowed.status == 200)
        #expect(allowed.body?["decision"]?.stringValue == "allow")

        // An unknown bearer never reaches the handler — the shim treats a non-200 as a block.
        #expect(try await postGhGate(publish, port: port, token: "wrong").status == 401)

        // A body the gate cannot read is denied rather than waved through.
        let malformed = try await postGhGate(
            .object(["cwd": .string("/repo")]), port: port, token: "gtok")
        #expect(malformed.status == 200)
        #expect(malformed.body?["decision"]?.stringValue == "deny")
        #expect(malformed.body?["reason"]?.stringValue?.contains("not run") == true)
    }

    @Test func commandEventRouteRecordsShimAndBatchAndRejectsBadToken() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        actor Captured {
            private(set) var calls: [MCPApprovalServer.CommandReportCall] = []
            func record(_ c: MCPApprovalServer.CommandReportCall) { calls.append(c) }
        }
        let captured = Captured()
        await server.registerCommandReport(token: "ctok") { call in
            Task { await captured.record(call) }
        }

        // A single shim report carries argv + capped output and is fanned out to one call.
        let shim = JSONValue.object([
            "type": .string("command"), "source": .string("shim"),
            "command": .string("grep"),
            "argv": .array([.string("grep"), .string("-rn"), .string("TODO")]),
            "cwd": .string("/repo"), "exitCode": .number(0), "durationMs": .number(12),
            "stdout": .string("src/a.swift:3:// TODO\n"), "stderr": .string(""),
            "truncated": .bool(false), "sessionId": .string("s1"),
        ])
        #expect(try await postCommandEvent(shim, port: port, token: "ctok") == 202)

        // A tracer batch fans out to one call per event.
        let batch = JSONValue.object([
            "type": .string("command-batch"), "source": .string("tracer"),
            "sessionId": .string("s1"),
            "events": .array([
                .object(["line": .string("npm install"), "cwd": .string("/repo"),
                         "exitCode": .number(0), "durationMs": .number(900)]),
                .object(["line": .string("make build"), "cwd": .string("/repo"),
                         "exitCode": .number(2), "durationMs": .number(1500)]),
            ]),
        ])
        #expect(try await postCommandEvent(batch, port: port, token: "ctok") == 202)

        var tries = 0
        while await captured.calls.count < 3 && tries < 200 {
            try await Task.sleep(for: .milliseconds(10)); tries += 1
        }
        let calls = await captured.calls
        #expect(calls.count == 3)
        let shimCall = try #require(calls.first { $0.source == .shim })
        #expect(shimCall.argv == ["grep", "-rn", "TODO"])
        #expect(shimCall.stdout.contains("TODO"))
        #expect(shimCall.durationMs == 12)
        let tracerCalls = calls.filter { $0.source == .tracer }
        #expect(tracerCalls.count == 2)
        #expect(tracerCalls.contains { $0.commandLine == "make build" && $0.exitCode == 2 })

        // An unknown bearer token is rejected.
        #expect(try await postCommandEvent(shim, port: port, token: "wrong") == 401)
    }

    @Test func fullHandshakeAndApprovalCall() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }
        #expect(port > 0)

        await server.register(token: "tok-1") { call in
            #expect(call.toolName == "Bash")
            #expect(call.input == ["command": "rm -rf build/"])
            #expect(call.toolUseID == "toolu_42")
            return .allow(updatedInput: call.input)
        }

        let initialize = try await post(
            [
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": ["protocolVersion": "2025-06-18"],
            ], port: port, token: "tok-1")
        #expect(initialize.status == 200)
        #expect(initialize.body?["result"]?["protocolVersion"]?.stringValue == "2025-06-18")
        #expect(initialize.body?["result"]?["serverInfo"]?["name"]?.stringValue == "nucleic-approval")

        let notification = try await post(
            ["jsonrpc": "2.0", "method": "notifications/initialized"], port: port, token: "tok-1")
        #expect(notification.status == 202)

        let toolsList = try await post(
            ["jsonrpc": "2.0", "id": 2, "method": "tools/list"], port: port, token: "tok-1")
        #expect(
            toolsList.body?["result"]?["tools"]?[0]?["name"]?.stringValue == "approve")

        let call = try await post(
            [
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": [
                    "name": "approve",
                    "arguments": [
                        "tool_name": "Bash",
                        "input": ["command": "rm -rf build/"],
                        "tool_use_id": "toolu_42",
                    ],
                ],
            ], port: port, token: "tok-1")
        #expect(call.status == 200)
        let text = call.body?["result"]?["content"]?[0]?["text"]?.stringValue
        #expect(text == #"{"behavior":"allow","updatedInput":{"command":"rm -rf build/"}}"#)
    }

    /// The write scope is the *only* thing separating two Orchestra workers editing one file (their
    /// locks are the supervisor's, LOCKING §11), so it has to survive the wire: declared on both
    /// dispatch tools, parsed per task, and tolerant of the bare-string form a model will inevitably
    /// send. It stays off the blocking worker shape, which locks under its own session.
    @Test func orchestraDispatchToolsCarryPerWorkerFileScopes() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        // A supervisor run: worker + plan + supervise registered together (a `supervise` handler
        // is what marks the token as the supervisor rather than the blocking-worker shape).
        let spawnedScopes = LockedBox<[OrchestraFileScope]>([])
        let reboundWorkerID = LockedBox<String?>(nil)
        let plannedScopes = LockedBox<[[OrchestraFileScope]]>([])
        await server.register(token: "orchestra") { _ in .deny(message: "n/a") }
        await server.registerOrchestraSupervise(token: "orchestra") { _ in
            OrchestraSuperviseResult(events: [], remainingRunning: 0)
        }
        await server.registerOrchestraWorker(token: "orchestra") { call in
            spawnedScopes.set(call.files)
            reboundWorkerID.set(call.rebindWorkerID)
            return .spawned(workerID: SessionID(rawValue: "w1"), title: "scan", model: "m")
        }
        await server.registerOrchestraPlan(token: "orchestra") { call in
            plannedScopes.set(call.batches.flatMap { $0.tasks.map(\.files) })
            return .dispatched(batches: [
                OrchestraDispatchedBatch(
                    name: "implement",
                    workers: [
                        OrchestraDispatchedWorker(workerID: SessionID(rawValue: "w1"), task: "header")
                    ])
            ])
        }

        let tools = (try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"], port: port, token: "orchestra")
            .body?["result"]?["tools"]?.arrayValue ?? [])
        // Declared on the single-spawn tool…
        let workerTool = tools.first { $0["name"]?.stringValue == "nucleic_worker" }
        let workerProps = workerTool?["inputSchema"]?["properties"]
        #expect(workerProps?["files"]?["type"]?.stringValue == "array")
        #expect(workerProps?["files"]?["items"]?["properties"]?["region"] != nil)
        #expect(workerProps?["worker_id"]?["type"]?.stringValue == "string")
        // …and on every task of the plan tool, which is the primary dispatch path.
        let planTool = tools.first { $0["name"]?.stringValue == "nucleic_delegate_plan" }
        let batchItems = planTool?["inputSchema"]?["properties"]?["batches"]?["items"]
        let taskItems = batchItems?["properties"]?["tasks"]?["items"]
        #expect(taskItems?["properties"]?["files"]?["items"]?["properties"]?["path"] != nil)

        // Object form on the spawn tool: path + region both reach the handler.
        _ = try await post(
            [
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": [
                    "name": "nucleic_worker",
                    "arguments": [
                        "task": "scan", "prompt": "check it",
                        "worker_id": "old-worker",
                        "files": [["path": "app.css", "region": "the header rules"]],
                    ],
                ],
            ], port: port, token: "orchestra")
        #expect(spawnedScopes.get() == [OrchestraFileScope(path: "app.css", region: "the header rules")])
        #expect(reboundWorkerID.get() == "old-worker")

        // Bare-string form, per task, on the plan tool: a model that writes `"files": ["a.swift"]`
        // gets a whole-file scope rather than a dropped one.
        _ = try await post(
            [
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": [
                    "name": "nucleic_delegate_plan",
                    "arguments": [
                        "plan": "split the file",
                        "batches": [
                            [
                                "name": "implement",
                                "tasks": [
                                    [
                                        "task": "header", "prompt": "write the header",
                                        "files": [["path": "app.css", "region": "the header rules"]],
                                    ],
                                    ["task": "footer", "prompt": "write the footer", "files": ["app.css"]],
                                    ["task": "quiet", "prompt": "read only"],
                                ],
                            ]
                        ],
                    ],
                ],
            ], port: port, token: "orchestra")
        #expect(plannedScopes.get() == [
            [OrchestraFileScope(path: "app.css", region: "the header rules")],
            [OrchestraFileScope(path: "app.css")],  // bare string → the whole file
            [],  // no scope named → unrestricted, as before
        ])

        // The blocking (Task-drop-in) worker has no supervisor holding its locks, so it must not
        // advertise a scope it can't be held to.
        await server.register(token: "blocking") { _ in .deny(message: "n/a") }
        await server.registerOrchestraWorker(token: "blocking") { _ in
            .spawned(workerID: SessionID(rawValue: "b1"), title: "t", model: "m")
        }
        let blockingTools = (try await post(
            ["jsonrpc": "2.0", "id": 4, "method": "tools/list"], port: port, token: "blocking")
            .body?["result"]?["tools"]?.arrayValue ?? [])
        let blockingTool = blockingTools.first { $0["name"]?.stringValue == "nucleic_worker" }
        let blockingProps = blockingTool?["inputSchema"]?["properties"]
        #expect(blockingProps?["prompt"] != nil)
        #expect(blockingProps?["files"] == nil)
        #expect(blockingProps?["worker_id"] == nil)
    }

    @Test func advertisesAndServesHostExecOnlyWhenRegistered() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        // Token without a host-exec handler: tool is hidden, and a direct call is refused.
        await server.register(token: "plain") { _ in .deny(message: "n/a") }
        let plainList = try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"], port: port, token: "plain")
        let plainNames = (plainList.body?["result"]?["tools"]?.arrayValue ?? [])
            .compactMap { $0["name"]?.stringValue }
        #expect(!plainNames.contains("host_exec"))

        let refused = try await post(
            [
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": ["name": "host_exec", "arguments": ["command": "echo hi"]],
            ], port: port, token: "plain")
        #expect(refused.body?["result"]?["content"]?[0]?["text"]?.stringValue
            == #"{"denied":true,"message":"Host execution is not enabled."}"#)

        // Token with a host-exec handler: tool is advertised and routed to the handler.
        await server.register(token: "host") { _ in .deny(message: "n/a") }
        await server.registerHostExec(token: "host") { call in
            #expect(call.command == "swift build && swift run Tool")
            // The required `reason` argument threads through to the handler untouched.
            #expect(call.reason == "builds a macOS binary the Linux sandbox can't")
            return .ran(exitCode: 0, stdout: "built\n", stderr: "")
        }
        let hostList = try await post(
            ["jsonrpc": "2.0", "id": 3, "method": "tools/list"], port: port, token: "host")
        let hostNames = (hostList.body?["result"]?["tools"]?.arrayValue ?? [])
            .compactMap { $0["name"]?.stringValue }
        #expect(hostNames.contains("host_exec"))

        let call = try await post(
            [
                "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                "params": [
                    "name": "host_exec",
                    "arguments": [
                        "command": "swift build && swift run Tool",
                        "reason": "builds a macOS binary the Linux sandbox can't",
                    ],
                ],
            ], port: port, token: "host")
        #expect(call.status == 200)
        let text = call.body?["result"]?["content"]?[0]?["text"]?.stringValue
        #expect(text == #"{"exit_code":0,"stderr":"","stdout":"built\n"}"#)
    }

    @Test func rejectsBadBearerToken() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }
        await server.register(token: "real-token") { _ in .deny(message: "n/a") }

        let wrong = try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "initialize"], port: port, token: "wrong")
        #expect(wrong.status == 401)
        let missing = try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "initialize"], port: port, token: nil)
        #expect(missing.status == 401)
    }

    // MARK: - Unix-domain-socket transport (vsock-relayed control plane)

    /// Raw HTTP/1.1 over a unix-domain socket via a plain `AF_UNIX` BSD client — what the framework's
    /// host-side relay (and an in-guest bridge) does once the control server is relayed over vsock.
    /// Sends one request with `Connection: close` so the server closes after responding and the
    /// client reads to EOF. Returns (status, parsed JSON body).
    func unixRequest(
        socketPath: String, method: String = "POST", route: String, token: String?, body: JSONValue
    ) async throws -> (status: Int, body: JSONValue?) {
        let bodyData = try body.encodedData()
        var head = "\(method) \(route) HTTP/1.1\r\nHost: nucleic\r\n"
        head += "Content-Type: application/json\r\n"
        if let token { head += "Authorization: Bearer \(token)\r\n" }
        head += "Content-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(bodyData)

        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let fd = socket(AF_UNIX, SOCK_STREAM, 0)
                guard fd >= 0 else {
                    cont.resume(throwing: POSIXError(.EIO))
                    return
                }
                defer { close(fd) }

                var addr = sockaddr_un()
                addr.sun_family = sa_family_t(AF_UNIX)
                let pathBytes = Array(socketPath.utf8)
                let capacity = MemoryLayout.size(ofValue: addr.sun_path)
                withUnsafeMutablePointer(to: &addr.sun_path) { raw in
                    raw.withMemoryRebound(to: CChar.self, capacity: capacity) { dst in
                        for (i, b) in pathBytes.enumerated() { dst[i] = CChar(bitPattern: b) }
                        dst[pathBytes.count] = 0
                    }
                }
                let rc = withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
                guard rc == 0 else {
                    cont.resume(throwing: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
                    return
                }

                payload.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var off = 0
                    while off < raw.count {
                        let n = write(fd, base + off, raw.count - off)
                        if n > 0 { off += n } else { break }
                    }
                }

                var received = Data()
                var buf = [UInt8](repeating: 0, count: 1 << 16)
                while true {
                    let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, 1 << 16) }
                    if n > 0 { received.append(contentsOf: buf[0..<n]) } else { break }
                }

                guard let sep = received.range(of: Data("\r\n\r\n".utf8)),
                    let headText = String(
                        data: received.subdata(in: received.startIndex..<sep.lowerBound),
                        encoding: .utf8)
                else {
                    cont.resume(returning: (-1, nil))
                    return
                }
                let statusLine = headText.components(separatedBy: "\r\n").first ?? ""
                let status = Int(
                    statusLine.split(separator: " ").dropFirst().first.map(String.init) ?? "")
                let bodyBytes = received.subdata(in: sep.upperBound..<received.endIndex)
                cont.resume(returning: (status ?? -1, try? JSONValue(parsing: bodyBytes)))
            }
        }
    }

    @Test func unixSocketTransportServesMCPAndInterceptorRoutes() async throws {
        // AF_UNIX paths are capped (~104 bytes on macOS), so the control socket must live at a short
        // path — the full Application Support *session* path would overflow `sun_path`. (The real
        // wiring binds under a short app-owned runtime dir, `…/Nucleic/run/<name>.sock`; this test
        // uses a short throwaway path.)
        let socket = "/tmp/nuc-mcp-\(UUID().uuidString.prefix(8)).sock"

        let server = MCPApprovalServer()
        let bound = try await server.start(unixSocketPath: socket)
        defer { Task { await server.stop() } }
        #expect(bound == socket)
        #expect(await server.boundUnixSocketPath == socket)
        // A real on-disk AF_UNIX socket the framework relay (an ordinary socket client) can connect
        // to — not an in-process-only Network.framework endpoint.
        #expect(FileManager.default.fileExists(atPath: socket))
        var st = stat()
        #expect(stat(socket, &st) == 0)
        #expect((st.st_mode & S_IFMT) == S_IFSOCK)

        // MCP JSON-RPC over the UDS returns the same server info as the TCP path.
        await server.register(token: "mtok") { _ in .deny(message: "n/a") }
        let initResp = try await unixRequest(
            socketPath: socket, route: "/mcp", token: "mtok",
            body: ["jsonrpc": "2.0", "id": 1, "method": "initialize"])
        #expect(initResp.status == 200)
        #expect(initResp.body?["result"]?["serverInfo"]?["name"]?.stringValue == "nucleic-approval")

        // An unknown bearer token is still rejected over the UDS.
        let unauth = try await unixRequest(
            socketPath: socket, route: "/mcp", token: "wrong",
            body: ["jsonrpc": "2.0", "id": 1, "method": "initialize"])
        #expect(unauth.status == 401)

        // A dedicated interceptor route (`/git-event`) reaches its handler over the UDS and 202s.
        actor Captured {
            private(set) var argv: [String]?
            func record(_ c: MCPApprovalServer.GitReportCall) { argv = c.argv }
        }
        let captured = Captured()
        await server.registerGitReport(token: "gtok") { call in
            Task { await captured.record(call) }
        }
        let gitResp = try await unixRequest(
            socketPath: socket, route: MCPApprovalServer.gitEventPath, token: "gtok",
            body: [
                "argv": ["merge", "feature/x"], "cwd": "/repo", "exitCode": 0,
                "subcommand": "merge", "sessionId": "s1",
            ])
        #expect(gitResp.status == 202)
        var tries = 0
        while await captured.argv == nil && tries < 200 {
            try await Task.sleep(for: .milliseconds(10))
            tries += 1
        }
        #expect(await captured.argv == ["merge", "feature/x"])
    }

    // MARK: - ApprovalServerRegistry (container-scoped shared server)

    // MARK: - Cancellation propagation into in-flight handler tasks

    private actor HandlerProbe {
        private var isTripped = false
        private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
        func trip() {
            isTripped = true
            let parked = waiters
            waiters.removeAll()
            for (_, waiter) in parked { waiter.resume(returning: true) }
        }
        /// Parks on a continuation that `trip()` resumes the moment the event happens, so the wait
        /// costs nothing when it fires and the bound only matters on a real regression. The 30 s
        /// default is wall-clock; a caller asserting a negative passes a short `withinMs`.
        func tripped(withinMs timeout: Int = 30_000) async -> Bool {
            if isTripped { return true }
            let id = UUID()
            let guardTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(timeout))
                await self?.expire(id)
            }
            defer { guardTask.cancel() }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                    waiters[id] = c
                }
            } onCancel: {
                Task { await self.expire(id) }
            }
        }
        private func expire(_ id: UUID) {
            waiters.removeValue(forKey: id)?.resume(returning: isTripped)
        }
    }

    /// Register a `nucleic_worker` handler that parks for far longer than any test timeout and
    /// reports (via the probes) when it starts and when task cancellation reaches it — the stand-in
    /// for a real spawn blocked on a whole worker session.
    private func registerParkingWorkerHandler(
        on server: MCPApprovalServer, token: String, started: HandlerProbe, cancelled: HandlerProbe
    ) async {
        await server.registerOrchestraWorker(token: token) { _ in
            await started.trip()
            do {
                try await Task.sleep(for: .seconds(60))
                return .denied(message: "handler was never cancelled")
            } catch {
                await cancelled.trip()
                return .denied(message: "spawn cancelled")
            }
        }
    }

    /// A run's teardown unregisters its bearer token; that must CANCEL the token's in-flight
    /// handler tasks — a `nucleic_worker` spawn parked inside the server must not keep working
    /// for a supervisor whose run has ended. (The connection itself stays open: on a shared
    /// control-container server it carries other sessions' traffic.)
    @Test func unregisterCancelsThatTokensInFlightHandlerTask() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        let started = HandlerProbe()
        let cancelled = HandlerProbe()
        await registerParkingWorkerHandler(
            on: server, token: "orch", started: started, cancelled: cancelled)

        let call = Task {
            try await self.post(
                [
                    "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                    "params": [
                        "name": "nucleic_worker",
                        "arguments": ["task": "scan", "prompt": "check it"],
                    ],
                ], port: port, token: "orch")
        }
        #expect(await started.tripped())

        await server.unregister(token: "orch")  // the supervisor's run ended (teardownRun)
        // Cancellation reaches the parked handler promptly — nowhere near its 60s park.
        #expect(await cancelled.tripped())
        // The unwound handler's reply still flushes to the still-open connection.
        let response = try await call.value
        #expect(response.body?["result"]?["content"]?[0]?["text"]?.stringValue
            == #"{"denied":true,"message":"spawn cancelled"}"#)
    }

    // MARK: - SSE keepalive for long-running tool calls

    /// One raw AF_UNIX client connection that stays open across exchanges (the other helpers here
    /// send one `Connection: close` request). Blocking reads run on a dispatch queue, with a timeout.
    private final class RawStream: @unchecked Sendable {
        private let descriptor: Int32
        private let lock = NSLock()
        private var received = Data()

        init(socketPath: String) throws {
            descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
            guard descriptor >= 0 else { throw POSIXError(.EIO) }
            // A write to a connection the server closed fails instead of raising SIGPIPE.
            var noSigPipe: Int32 = 1
            setsockopt(
                descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe,
                socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = Array(socketPath.utf8)
            let capacity = MemoryLayout.size(ofValue: addr.sun_path)
            withUnsafeMutablePointer(to: &addr.sun_path) { raw in
                raw.withMemoryRebound(to: CChar.self, capacity: capacity) { dst in
                    for (i, b) in pathBytes.enumerated() { dst[i] = CChar(bitPattern: b) }
                    dst[pathBytes.count] = 0
                }
            }
            let rc = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard rc == 0 else {
                let failure = errno
                close(descriptor)
                throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
            }
        }

        func shutdown() { close(descriptor) }

        /// Everything received since the last `forget()`, lower-cased.
        var text: String { lock.withLock { String(decoding: received, as: UTF8.self) }.lowercased() }
        func forget() { lock.withLock { received.removeAll() } }

        func transmit(_ request: String) {
            let bytes = Array(request.utf8)
            var offset = 0
            while offset < bytes.count {
                let n = bytes[offset...].withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
                if n <= 0 { return }
                offset += n
            }
        }

        /// Reads until `needle` (compared lower-cased) has arrived: true; false when the peer ended
        /// or `seconds` passed first.
        func waitFor(_ needle: String, seconds: TimeInterval = 10) async -> Bool {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let deadline = Date().addingTimeInterval(seconds)
                    while true {
                        if self.text.contains(needle.lowercased()) {
                            continuation.resume(returning: true)
                            return
                        }
                        if self.readMore(until: deadline) != 1 {
                            continuation.resume(returning: false)
                            return
                        }
                    }
                }
            }
        }

        /// Reads until the peer closes: true; false when `seconds` pass first.
        func waitForEnd(seconds: TimeInterval = 10) async -> Bool {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let deadline = Date().addingTimeInterval(seconds)
                    while true {
                        let state = self.readMore(until: deadline)
                        if state != 1 {
                            continuation.resume(returning: state == 0)
                            return
                        }
                    }
                }
            }
        }

        /// 1: bytes arrived; 0: the peer closed; -1: the deadline passed.
        private func readMore(until deadline: Date) -> Int {
            while true {
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 { return -1 }
                var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                let ready = poll(&poller, 1, Int32(min(remaining, 1) * 1000))
                if ready < 0 && errno == EINTR { continue }
                if ready <= 0 { continue }
                var buffer = [UInt8](repeating: 0, count: 1 << 16)
                let n = read(descriptor, &buffer, buffer.count)
                if n <= 0 { return 0 }
                lock.withLock { received.append(contentsOf: buffer[0..<n]) }
                return 1
            }
        }
    }

    private static func rawPost(
        token: String, body: String, accept: String, connection: String? = nil
    ) -> String {
        var head = "POST /mcp HTTP/1.1\r\nHost: nucleic\r\nContent-Type: application/json\r\n"
        head += "Accept: \(accept)\r\nAuthorization: Bearer \(token)\r\n"
        if let connection { head += "Connection: \(connection)\r\n" }
        head += "Content-Length: \(body.utf8.count)\r\n\r\n"
        return head + body
    }

    /// An SSE-streamed `tools/call` is chunk-framed and, unless the client asked to close, leaves
    /// its connection open for the next request; unregistering its token mid-stream still closes
    /// the connection at once.
    @Test func anSSEToolCallKeepsItsConnectionUnlessToldToCloseAndTokenReleaseEndsIt() async throws {
        let socket = "/tmp/nuc-sse-\(UUID().uuidString.prefix(8)).sock"
        let server = MCPApprovalServer(sseKeepaliveInterval: .milliseconds(50))
        _ = try await server.start(unixSocketPath: socket)
        defer { Task { await server.stop() } }

        await server.register(token: "sse-quick") { _ in .deny(message: "n/a") }
        await server.register(token: "sse-slow") { _ in
            try? await Task.sleep(for: .seconds(60))
            return .deny(message: "late")
        }
        let call =
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"approve","arguments":{"tool_name":"Bash","input":{}}}}"#
        let list = #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#
        let terminator = "\r\n0\r\n\r\n"

        // No `Connection` header: chunked, keep-alive, ended by the terminating chunk, and the
        // same connection answers a second request.
        let reused = try RawStream(socketPath: socket)
        defer { reused.shutdown() }
        reused.transmit(
            Self.rawPost(token: "sse-quick", body: call, accept: "text/event-stream"))
        #expect(await reused.waitFor(terminator))
        let stream = reused.text
        #expect(stream.contains("content-type: text/event-stream"))
        #expect(stream.contains("transfer-encoding: chunked"))
        #expect(stream.contains("connection: keep-alive"))
        #expect(stream.contains("data: "))
        reused.forget()
        reused.transmit(Self.rawPost(token: "sse-quick", body: list, accept: "application/json"))
        #expect(await reused.waitFor("\"result\""))
        #expect(reused.text.hasPrefix("http/1.1 200"))

        // `Connection: close`: the head says so and the server closes after the stream.
        let closing = try RawStream(socketPath: socket)
        defer { closing.shutdown() }
        closing.transmit(
            Self.rawPost(
                token: "sse-quick", body: call, accept: "text/event-stream", connection: "close"))
        #expect(await closing.waitFor(terminator))
        #expect(closing.text.contains("connection: close"))
        #expect(await closing.waitForEnd())

        // A stream still open when its token is unregistered is closed at once.
        let cut = try RawStream(socketPath: socket)
        defer { cut.shutdown() }
        cut.transmit(Self.rawPost(token: "sse-slow", body: call, accept: "text/event-stream"))
        #expect(await cut.waitFor("keepalive"))
        await server.unregister(token: "sse-slow")
        #expect(await cut.waitForEnd(), "the stream outlived its token")
    }

}

/// Decoding tests for the hydrashell `shell-batch` body (`POST /shell-event`; docs/HYDRASHELL.md §6.1).
@Suite struct ShellReportParsingTests {
    func batch(_ events: [JSONValue]) -> JSONValue {
        .object([
            "type": .string("shell-batch"), "source": .string("hydrashell"),
            "sessionId": .string("sess-1"), "shellId": .string("ab-12"),
            "environmentKind": .string("container"),
            "environmentId": .string("container:scratch-build"),
            "environmentLabel": .string("scratch-build"),
            "events": .array(events),
        ])
    }

    @Test func decodesExecEvent() throws {
        let calls = MCPApprovalServer.parseShellBatch(
            batch([
                .object([
                    "kind": .string("exec"), "seq": .number(1), "ts": .number(1),
                    "argv": .array([.string("grep"), .string("-n"), .string("todo")]),
                    "cwd": .string("/workspace"), "exitCode": .number(1),
                    "durationMs": .number(12),
                ])
            ]))
        #expect(calls.count == 1)
        #expect(calls[0].sessionID == "sess-1")
        #expect(calls[0].environment == HydrashellEnvironment.container(name: "scratch-build"))
        #expect(
            calls[0].kind
                == .exec(
                    argv: ["grep", "-n", "todo"], cwd: "/workspace", exitCode: 1, durationMs: 12,
                    pipeline: nil))
    }

    /// The Linux-VM drain path (docs/HYDRASHELL.md §6.2, §7.4, M4): hydrashell inside a VM spools batches to disk
    /// and the guest agent hands them back as base64 NDJSON. `decodeBatches` splits that blob back into
    /// `shell-batch` objects — one per line — which then run through `parseShellBatch` exactly as the
    /// container `/shell-event` route does. A partial trailing line (a batch the guest caught mid-write)
    /// must be skipped, not throw.
    @Test func drainDecodesBase64NDJSONBatches() throws {
        let b1 = batch([
            .object([
                "kind": .string("exec"), "argv": .array([.string("git"), .string("status")]),
                "cwd": .string("/workspace"), "exitCode": .number(0),
            ])
        ])
        let b2 = batch([
            .object(["kind": .string("cd"), "from": .string("/workspace"), "to": .string("/tmp")])
        ])
        var blob = Data()
        blob.append(try b1.encodedData()); blob.append(0x0A)
        blob.append(try b2.encodedData()); blob.append(0x0A)
        blob.append(Data(#"{"type":"shell-batch","even"#.utf8))  // truncated, no trailing newline

        let batches = MacVMAgentWire.ShellEvents.decodeBatches(base64: blob.base64EncodedString())
        #expect(batches.count == 2)  // the partial trailing line is dropped, not fatal
        let calls = batches.flatMap { MCPApprovalServer.parseShellBatch($0) }
        #expect(calls.count == 2)
        #expect(
            calls[0].kind
                == .exec(
                    argv: ["git", "status"], cwd: "/workspace", exitCode: 0, durationMs: nil,
                    pipeline: nil))
        #expect(calls[1].kind == .cd(from: "/workspace", to: "/tmp"))
    }

}
