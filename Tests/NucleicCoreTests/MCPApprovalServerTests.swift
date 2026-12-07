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

    /// POST to the dedicated `/git-event` route the in-container git shim reports to.
    func postGitEvent(_ body: JSONValue, port: UInt16, token: String?) async throws -> Int {
        var request = URLRequest(
            url: URL(string: "http://127.0.0.1:\(port)\(MCPApprovalServer.gitEventPath)")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try body.encodedData()
        let (_, response) = try await URLSession.shared.data(for: request)
        return (response as? HTTPURLResponse)?.statusCode ?? -1
    }

    @Test func gitEventRouteRecordsReportAndRejectsBadToken() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()

        actor Captured {
            private(set) var argv: [String]?
            private(set) var exitCode: Int?
            func record(_ c: MCPApprovalServer.GitReportCall) { argv = c.argv; exitCode = c.exitCode }
        }
        let captured = Captured()
        await server.registerGitReport(token: "gtok") { call in
            Task { await captured.record(call) }
        }

        let body = JSONValue.object([
            "argv": .array([.string("merge"), .string("feature/x")]),
            "cwd": .string("/repo"),
            "exitCode": .number(0),
            "subcommand": .string("merge"),
            "sessionId": .string("s1"),
        ])
        // A registered token is accepted (202) and the report reaches the handler.
        #expect(try await postGitEvent(body, port: port, token: "gtok") == 202)
        var tries = 0
        while await captured.argv == nil && tries < 200 {
            try await Task.sleep(for: .milliseconds(10)); tries += 1
        }
        #expect(await captured.argv == ["merge", "feature/x"])
        #expect(await captured.exitCode == 0)

        // An unknown bearer token is rejected.
        #expect(try await postGitEvent(body, port: port, token: "wrong") == 401)
    }

    /// POST to the dedicated `/gh-event` route the in-container gh shim reports to.
    func postGhEvent(_ body: JSONValue, port: UInt16, token: String?) async throws -> Int {
        var request = URLRequest(
            url: URL(string: "http://127.0.0.1:\(port)\(MCPApprovalServer.ghEventPath)")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try body.encodedData()
        let (_, response) = try await URLSession.shared.data(for: request)
        return (response as? HTTPURLResponse)?.statusCode ?? -1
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

    @Test func ghEventRouteRecordsReportAndRejectsBadToken() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()

        actor Captured {
            private(set) var argv: [String]?
            func record(_ c: MCPApprovalServer.GhReportCall) { argv = c.argv }
        }
        let captured = Captured()
        await server.registerGhReport(token: "gtok") { call in
            Task { await captured.record(call) }
        }

        let body = JSONValue.object([
            "argv": .array([.string("pr"), .string("create"), .string("--title"), .string("Fix")]),
            "cwd": .string("/repo"),
            "exitCode": .number(0),
            "subcommand": .string("pr"),
            "sessionId": .string("s1"),
        ])
        #expect(try await postGhEvent(body, port: port, token: "gtok") == 202)
        var tries = 0
        while await captured.argv == nil && tries < 200 {
            try await Task.sleep(for: .milliseconds(10)); tries += 1
        }
        #expect(await captured.argv == ["pr", "create", "--title", "Fix"])

        #expect(try await postGhEvent(body, port: port, token: "wrong") == 401)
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

    @Test func advertisesAndServesOrchestraWorkerOnlyWhenRegistered() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        await server.register(token: "plain") { _ in .deny(message: "n/a") }
        let plainList = try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"], port: port, token: "plain")
        let plainNames = (plainList.body?["result"]?["tools"]?.arrayValue ?? [])
            .compactMap { $0["name"]?.stringValue }
        #expect(!plainNames.contains("nucleic_worker"))

        let refused = try await post(
            [
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": ["name": "nucleic_worker", "arguments": ["task": "scan", "prompt": "check it"]],
            ], port: port, token: "plain")
        #expect(refused.body?["result"]?["content"]?[0]?["text"]?.stringValue
            == #"{"denied":true,"message":"Nucleic-managed Orchestra workers are not enabled."}"#)

        let childID = SessionID(rawValue: "child-1")
        await server.register(token: "orchestra") { _ in .deny(message: "n/a") }
        await server.registerOrchestraWorker(token: "orchestra") { call in
            #expect(call.task == "scan")
            #expect(call.prompt == "check it")
            return .spawned(workerID: childID, title: "scan", model: "claude-sonnet-5-5")
        }
        let orchestraList = try await post(
            ["jsonrpc": "2.0", "id": 3, "method": "tools/list"], port: port, token: "orchestra")
        let orchestraTools = orchestraList.body?["result"]?["tools"]?.arrayValue ?? []
        let orchestraNames = orchestraTools.compactMap { $0["name"]?.stringValue }
        #expect(orchestraNames.contains("nucleic_worker"))
        // The concurrency contract: Claude Code parallelizes an MCP tool's calls only when the
        // tool advertises `readOnlyHint`. Without it, several nucleic_worker calls in one
        // assistant block execute one-at-a-time and the Orchestra fan-out serializes.
        let workerTool = orchestraTools.first { $0["name"]?.stringValue == "nucleic_worker" }
        #expect(workerTool?["annotations"]?["readOnlyHint"] == .bool(true))

        let call = try await post(
            [
                "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                "params": ["name": "nucleic_worker", "arguments": ["task": "scan", "prompt": "check it"]],
            ], port: port, token: "orchestra")
        #expect(call.status == 200)
        #expect(call.body?["result"]?["content"]?[0]?["text"]?.stringValue
            == #"{"model":"claude-sonnet-5-5","ok":true,"status":"running","title":"scan","worker_id":"child-1"}"#)
    }

    /// The spawn's pre-rename wire name still dispatches. A CLI resumed from a session recorded
    /// before the Workers rename can have `nucleic_subagent` in its allow-list and in flight; the
    /// alias is accepted so that call spawns a worker instead of being refused as unknown. It is
    /// deliberately *not* advertised — new turns only ever learn the current name.
    @Test func servesTheLegacySpawnNameWithoutAdvertisingIt() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        let childID = SessionID(rawValue: "child-legacy")
        await server.register(token: "orchestra") { _ in .deny(message: "n/a") }
        await server.registerOrchestraWorker(token: "orchestra") { call in
            #expect(call.task == "scan")
            return .spawned(workerID: childID, title: "scan", model: "claude-sonnet-5-5")
        }

        let list = try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"], port: port, token: "orchestra")
        let names = (list.body?["result"]?["tools"]?.arrayValue ?? [])
            .compactMap { $0["name"]?.stringValue }
        #expect(names.contains(MCPApprovalServer.orchestraWorkerToolName))
        #expect(!names.contains(MCPApprovalServer.legacyOrchestraWorkerToolName))

        let call = try await post(
            [
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": [
                    "name": .string(MCPApprovalServer.legacyOrchestraWorkerToolName),
                    "arguments": ["task": "scan", "prompt": "check it"],
                ],
            ], port: port, token: "orchestra")
        #expect(call.status == 200)
        #expect(call.body?["result"]?["content"]?[0]?["text"]?.stringValue
            == #"{"model":"claude-sonnet-5-5","ok":true,"status":"running","title":"scan","worker_id":"child-legacy"}"#)
    }

    /// The plan tool is the supervisor's primary dispatch path: advertised only for a supervisor run,
    /// parsed into batches from its input schema (the structured output), and refused with a readable
    /// denial when the session isn't a supervisor.
    @Test func advertisesAndServesOrchestraPlanOnlyWhenRegistered() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        await server.register(token: "plain") { _ in .deny(message: "n/a") }
        let plainNames = (try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"], port: port, token: "plain")
            .body?["result"]?["tools"]?.arrayValue ?? []).compactMap { $0["name"]?.stringValue }
        #expect(!plainNames.contains("nucleic_delegate_plan"))

        let refused = try await post(
            [
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": [
                    "name": "nucleic_delegate_plan",
                    "arguments": ["plan": "do it", "batches": []],
                ],
            ], port: port, token: "plain")
        #expect(refused.body?["result"]?["content"]?[0]?["text"]?.stringValue?
            .contains("not enabled") == true)

        await server.register(token: "orchestra") { _ in .deny(message: "n/a") }
        await server.registerOrchestraPlan(token: "orchestra") { call in
            #expect(call.plan == "explore then build")
            #expect(call.batches.count == 2)
            #expect(call.batches[0].name == "explore")
            #expect(call.batches[0].purpose == "research")
            #expect(call.batches[0].tasks.count == 2)
            #expect(call.batches[1].tasks.first?.prompt == "write the code")
            #expect(call.sequences.count == 1)
            #expect(call.sequences[0].tasks.map(\.task) == ["inspect", "verify"])
            return .dispatched(batches: [
                OrchestraDispatchedBatch(
                    name: "explore",
                    workers: [
                        OrchestraDispatchedWorker(workerID: SessionID(rawValue: "w1"), task: "read A"),
                        OrchestraDispatchedWorker(workerID: SessionID(rawValue: "w2"), task: "read B"),
                    ]),
                OrchestraDispatchedBatch(
                    name: "implement",
                    workers: [
                        OrchestraDispatchedWorker(workerID: SessionID(rawValue: "w3"), task: "build")
                    ]),
                OrchestraDispatchedBatch(
                    name: "pipeline", mode: .sequence,
                    workers: [
                        OrchestraDispatchedWorker(
                            workerID: SessionID(rawValue: "w4"), task: "inspect"),
                        OrchestraDispatchedWorker(
                            workerID: SessionID(rawValue: "w5"), task: "verify",
                            dependsOnWorkerID: SessionID(rawValue: "w4")),
                    ]),
            ])
        }

        let tools = (try await post(
            ["jsonrpc": "2.0", "id": 3, "method": "tools/list"], port: port, token: "orchestra")
            .body?["result"]?["tools"]?.arrayValue ?? [])
        let planTool = tools.first { $0["name"]?.stringValue == "nucleic_delegate_plan" }
        #expect(planTool != nil)
        // Same concurrency contract as the single-spawn tool: it may ride beside other calls.
        #expect(planTool?["annotations"]?["readOnlyHint"] == .bool(true))
        // The schema IS the structured-output contract, so the nested task shape must be declared.
        let batchItems = planTool?["inputSchema"]?["properties"]?["batches"]?["items"]
        #expect(batchItems?["properties"]?["name"] != nil)
        #expect(batchItems?["properties"]?["tasks"]?["items"]?["properties"]?["prompt"] != nil)
        let sequenceItems = planTool?["inputSchema"]?["properties"]?["sequences"]?["items"]
        #expect(sequenceItems?["properties"]?["tasks"]?["items"]?["properties"]?["prompt"] != nil)

        let call = try await post(
            [
                "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                "params": [
                    "name": "nucleic_delegate_plan",
                    "arguments": [
                        "plan": "explore then build",
                        "batches": [
                            [
                                "name": "explore", "purpose": "research",
                                "tasks": [
                                    ["task": "read A", "prompt": "read file A"],
                                    ["task": "read B", "prompt": "read file B"],
                                ],
                            ],
                            [
                                "name": "implement",
                                "tasks": [["task": "build", "prompt": "write the code"]],
                            ],
                        ],
                        "sequences": [
                            [
                                "name": "pipeline", "purpose": "ordered check",
                                "tasks": [
                                    ["task": "inspect", "prompt": "inspect it"],
                                    ["task": "verify", "prompt": "verify the inspection"],
                                ],
                            ]
                        ],
                    ],
                ],
            ], port: port, token: "orchestra")
        #expect(call.status == 200)
        let text = call.body?["result"]?["content"]?[0]?["text"]?.stringValue
        #expect(text?.contains(#""total_spawned":5"#) == true)
        #expect(text?.contains(#""worker_id":"w5""#) == true)
        #expect(text?.contains(#""depends_on_worker_id":"w4""#) == true)
    }

    /// Fable 5.2 delegates as readily as its prompts invite, so both of the supervisor's dispatch
    /// tools open with what a worker costs (Anthropic's recommended shape: cost first, then when
    /// delegating pays, then how to brief). The blocking worker shape is spawned by a worker, not by
    /// a supervisor planning a fan-out, and stays a plain Task drop-in.
    @Test func supervisorDispatchToolsLeadWithWorkerCost() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        await server.register(token: "sup") { _ in .deny(message: "n/a") }
        await server.registerOrchestraSupervise(token: "sup") { _ in
            OrchestraSuperviseResult(events: [], remainingRunning: 0)
        }
        await server.registerOrchestraWorker(token: "sup") { _ in
            .spawned(workerID: SessionID(rawValue: "w1"), title: "t", model: "m")
        }
        await server.registerOrchestraPlan(token: "sup") { _ in .dispatched(batches: []) }
        await server.register(token: "blocking") { _ in .deny(message: "n/a") }
        await server.registerOrchestraWorker(token: "blocking") { _ in
            .spawned(workerID: SessionID(rawValue: "w2"), title: "t", model: "m")
        }

        func description(_ tool: String, token: String) async throws -> String? {
            let tools = (try await post(
                ["jsonrpc": "2.0", "id": 1, "method": "tools/list"], port: port, token: token)
                .body?["result"]?["tools"]?.arrayValue ?? [])
            return tools.first { $0["name"]?.stringValue == tool }?["description"]?.stringValue
        }

        let lead = MCPApprovalServer.orchestraDelegationCostLead
        let plan = try await description("nucleic_delegate_plan", token: "sup")
        let worker = try await description("nucleic_worker", token: "sup")
        #expect(plan?.hasPrefix(lead) == true)
        #expect(worker?.hasPrefix(lead) == true)
        // The rest of each description is still there after the lead.
        #expect(plan?.contains("Submit your delegation plan") == true)
        #expect(worker?.contains("Spawn one Nucleic-managed worker") == true)
        let blocking = try await description("nucleic_worker", token: "blocking")
        #expect(blocking?.contains("BLOCKING") == true)
        #expect(blocking?.contains(lead) == false)

        // The lead prices a worker, asks for few end-to-end tasks, and makes verify-only workers
        // the exception.
        let text = lead.lowercased()
        #expect(text.hasPrefix("cost first"))
        #expect(text.contains("number of workers is the main cost"))
        #expect(text.contains("few, substantial tasks"))
        #expect(text.contains("only job is to explore for, re-check, review, or verify"))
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

    /// The supervisor states each task's purpose and effort and Nucleic routes the worker's model
    /// from them — so both must survive the wire on both dispatch paths, and neither tool may hint
    /// at which model a pair buys. Off-menu values parse to "unstated" rather than failing the
    /// spawn: the classifier fallback is what catches them.
    @Test func orchestraDispatchToolsCarrySupervisorStatedPurposeAndEffort() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        let spawnedIntent = LockedBox<OrchestraTaskIntent?>(nil)
        let plannedIntents = LockedBox<[OrchestraTaskIntent]>([])
        await server.register(token: "orchestra") { _ in .deny(message: "n/a") }
        await server.registerOrchestraSupervise(token: "orchestra") { _ in
            OrchestraSuperviseResult(events: [], remainingRunning: 0)
        }
        await server.registerOrchestraWorker(token: "orchestra") { call in
            spawnedIntent.set(call.intent)
            return .spawned(workerID: SessionID(rawValue: "w1"), title: "t", model: "m")
        }
        await server.registerOrchestraPlan(token: "orchestra") { call in
            plannedIntents.set(
                call.batches.flatMap { $0.tasks.map(\.intent) }
                    + call.sequences.flatMap { $0.tasks.map(\.intent) })
            return .dispatched(batches: [])
        }

        let tools = (try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"], port: port, token: "orchestra")
            .body?["result"]?["tools"]?.arrayValue ?? [])
        // Every label a language-model layer may name, including ANALYSIS and MATHSCIENCE (which the
        // Core ML model's trained `classifiable` set does not have).
        let purposeEnum = JSONValue.array(
            PromptPurpose.modelLabels.map { .string($0.classifierToken) })
        #expect(purposeEnum.arrayValue?.contains(.string("ANALYSIS")) == true)
        let effortEnum = JSONValue.array(EffortLadder.efforts.map { .string($0) })

        // The single-spawn tool. `purpose` is required of a supervisor — omitting it costs the
        // inference trip this whole path exists to avoid.
        let workerTool = tools.first { $0["name"]?.stringValue == "nucleic_worker" }
        let workerSchema = workerTool?["inputSchema"]
        #expect(workerSchema?["properties"]?["purpose"]?["enum"] == purposeEnum)
        #expect(workerSchema?["properties"]?["effort"]?["enum"] == effortEnum)
        #expect(workerSchema?["required"]?.arrayValue?.contains(.string("purpose")) == true)
        #expect(workerSchema?["required"]?.arrayValue?.contains(.string("effort")) == false)

        // …and every task of the plan tool, batches and sequences alike: one plan routinely mixes a
        // throwaway lookup with the hard work that consumes it.
        let planSchema = tools.first { $0["name"]?.stringValue == "nucleic_delegate_plan" }?[
            "inputSchema"]
        for group in ["batches", "sequences"] {
            let taskItems = planSchema?["properties"]?[group]?["items"]?["properties"]?["tasks"]?[
                "items"]
            #expect(taskItems?["properties"]?["purpose"]?["enum"] == purposeEnum)
            #expect(taskItems?["properties"]?["effort"]?["enum"] == effortEnum)
            #expect(taskItems?["required"]?.arrayValue?.contains(.string("purpose")) == true)
        }

        // The supervisor states intent, never a SKU, and is never shown what its labels resolve to
        // — the mapping depends on the user's providers, pin, and quota, and a supervisor that
        // could reason about models would optimize for them instead of describing the work.
        for tool in [workerTool, tools.first { $0["name"]?.stringValue == "nucleic_delegate_plan" }] {
            let json = String(decoding: try #require(tool).encodedData(), as: UTF8.self).lowercased()
            for sku in ["claude-", "gpt-", "grok", "opus", "sonnet", "haiku", "fable", "gemini"] {
                #expect(!json.contains(sku), "\(sku) leaked into a dispatch tool's schema")
            }
        }

        // On the wire, spawn path: effort words map onto the routing ladder.
        _ = try await post(
            [
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": [
                    "name": "nucleic_worker",
                    "arguments": [
                        "task": "trace it", "prompt": "find why the build hangs",
                        "purpose": "DEBUGGING", "effort": "xhigh",
                    ],
                ],
            ], port: port, token: "orchestra")
        #expect(spawnedIntent.get() == OrchestraTaskIntent(purpose: .debugging, level: .deep))

        // Off-menu on either field degrades to unstated for that field alone, never a failed spawn.
        _ = try await post(
            [
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": [
                    "name": "nucleic_worker",
                    "arguments": [
                        "task": "t", "prompt": "p", "purpose": "MAGIC", "effort": "turbo",
                    ],
                ],
            ], port: port, token: "orchestra")
        #expect(spawnedIntent.get() == .unspecified)

        // And on the plan path, per task, in both group kinds.
        _ = try await post(
            [
                "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                "params": [
                    "name": "nucleic_delegate_plan",
                    "arguments": [
                        "plan": "look, then build",
                        "batches": [
                            [
                                "name": "explore",
                                "tasks": [
                                    [
                                        "task": "skim", "prompt": "read the module",
                                        "purpose": "REVIEW", "effort": "low",
                                    ],
                                    ["task": "silent", "prompt": "no intent stated"],
                                ],
                            ]
                        ],
                        "sequences": [
                            [
                                "name": "build",
                                "tasks": [
                                    [
                                        "task": "api", "prompt": "write the endpoint",
                                        "purpose": "BACKEND", "effort": "max",
                                    ]
                                ],
                            ]
                        ],
                    ],
                ],
            ], port: port, token: "orchestra")
        #expect(plannedIntents.get() == [
            OrchestraTaskIntent(purpose: .review, level: .quick),
            .unspecified,
            OrchestraTaskIntent(purpose: .backendImpl, level: .max),
        ])

        // A blocking worker inherits its parent's model, so it has nothing to route: asking it for
        // a purpose would be a question with no consumer.
        await server.register(token: "blocking") { _ in .deny(message: "n/a") }
        await server.registerOrchestraWorker(token: "blocking") { _ in
            .spawned(workerID: SessionID(rawValue: "b1"), title: "t", model: "m")
        }
        let blockingProps = (try await post(
            ["jsonrpc": "2.0", "id": 5, "method": "tools/list"], port: port, token: "blocking")
            .body?["result"]?["tools"]?.arrayValue ?? [])
            .first { $0["name"]?.stringValue == "nucleic_worker" }?["inputSchema"]?["properties"]
        #expect(blockingProps?["purpose"] == nil)
        #expect(blockingProps?["effort"] == nil)
    }

    /// The shared platform-tool runtime is the adapter seam used by Claude, Codex, and ACP agents.
    /// Pin the optional worker id through that second hop too — parsing it in MCPApprovalServer is
    /// insufficient if the backend drops it while constructing `OrchestraWorkerRequest`.
    @Test func orchestraRuntimeForwardsWorkerIDForRebinding() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }
        let rebound = LockedBox<SessionID?>(nil)
        let runtime = ToolRuntimeHarness()
        let run = RunSpec(
            sessionID: SessionID(rawValue: "supervisor"), worktree: "/repo",
            prompt: AgentInput(parts: []), orchestraActive: true,
            orchestraWorkerSpawner: { request in
                rebound.set(request.rebindWorkerID)
                return .spawned(
                    workerID: request.rebindWorkerID ?? SessionID(rawValue: "new"),
                    title: request.task, model: "m")
            },
            orchestraSuperviseHandler: { _ in
                OrchestraSuperviseResult(events: [], remainingRunning: 0)
            })
        await runtime.registerNucleicTools(on: server, token: "supervisor", run: run)

        _ = try await post(
            [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": [
                    "name": "nucleic_worker",
                    "arguments": [
                        "task": "continue", "prompt": "resume the audit",
                        "worker_id": "persisted-worker",
                    ],
                ],
            ], port: port, token: "supervisor")
        #expect(rebound.get() == SessionID(rawValue: "persisted-worker"))
    }

    /// `nucleic_ask_user` is Nucleic's cross-provider `AskUserQuestion`. It must be advertised whenever
    /// a run can reach the user, and — the load-bearing part — a payload with no usable questions must
    /// come back as a readable "unavailable" rather than parking the agent on a card nobody can answer.
    @Test func advertisesAndServesAskUserOnlyWhenRegistered() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        await server.register(token: "plain") { _ in .deny(message: "n/a") }
        let plainNames = (try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"], port: port, token: "plain")
            .body?["result"]?["tools"]?.arrayValue ?? []).compactMap { $0["name"]?.stringValue }
        #expect(!plainNames.contains("nucleic_ask_user"))

        let refused = try await post(
            [
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": [
                    "name": "nucleic_ask_user",
                    "arguments": ["questions": [["question": "A or B?", "options": [["label": "A"]]]]],
                ],
            ], port: port, token: "plain")
        #expect(refused.body?["result"]?["content"]?[0]?["text"]?.stringValue?
            .contains("user_unavailable") == true)

        await server.register(token: "asker") { _ in .deny(message: "n/a") }
        await server.registerAskUser(token: "asker") { call in
            #expect(call.questions.count == 1)
            #expect(call.questions[0].question == "Ship it?")
            #expect(call.questions[0].options.map(\.label) == ["Yes", "No"])
            return .answered(answers: [(question: "Ship it?", labels: ["Yes"])])
        }

        let advertised = try await post(
            ["jsonrpc": "2.0", "id": 3, "method": "tools/list"], port: port, token: "asker")
            .body?["result"]?["tools"]?.arrayValue ?? []
        let names = advertised.compactMap { $0["name"]?.stringValue }
        #expect(names.contains("nucleic_ask_user"))

        // Match Claude Code's documented AskUserQuestion contract rather than relying on prose in
        // the tool description: 1-4 questions, 2-4 options, a 12-character header, and the same
        // required fields. MCP clients can then validate/generate the native shape consistently.
        let schema = try #require(
            advertised.first { $0["name"]?.stringValue == "nucleic_ask_user" }?["inputSchema"])
        let questionsSchema = try #require(schema["properties"]?["questions"])
        #expect(questionsSchema["minItems"]?.intValue == 1)
        #expect(questionsSchema["maxItems"]?.intValue == 4)
        let questionItem = try #require(questionsSchema["items"])
        #expect(questionItem["properties"]?["header"]?["maxLength"]?.intValue == 12)
        #expect(questionItem["properties"]?["options"]?["minItems"]?.intValue == 2)
        #expect(questionItem["properties"]?["options"]?["maxItems"]?.intValue == 4)
        let required = Set(
            (questionItem["required"]?.arrayValue ?? []).compactMap(\.stringValue))
        #expect(required == ["question", "header", "options", "multiSelect"])

        let answered = try await post(
            [
                "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                "params": [
                    "name": "nucleic_ask_user",
                    "arguments": [
                        "questions": [
                            [
                                "question": "Ship it?", "header": "Ship",
                                "options": [["label": "Yes"], ["label": "No"]],
                            ]
                        ]
                    ],
                ],
            ], port: port, token: "asker")
        #expect(answered.body?["result"]?["content"]?[0]?["text"]?.stringValue
            == #"{"answered":[{"labels":["Yes"],"question":"Ship it?"}],"answers":{"Ship it?":"Yes"},"ok":true}"#)

        // A malformed payload never reaches the human: it short-circuits with guidance instead.
        let empty = try await post(
            [
                "jsonrpc": "2.0", "id": 5, "method": "tools/call",
                "params": ["name": "nucleic_ask_user", "arguments": ["questions": []]],
            ], port: port, token: "asker")
        #expect(empty.body?["result"]?["content"]?[0]?["text"]?.stringValue?
            .contains("user_unavailable") == true)
    }

    /// A supervise call can name a batch to wait for; the name reaches the handler, and a blank one
    /// reads as "no batch" rather than a batch literally named "".
    @Test func supervisePassesTheAwaitedBatchThrough() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        let seen = AwaitedBatchLog()
        await server.register(token: "sup") { _ in .deny(message: "n/a") }
        await server.registerOrchestraSupervise(token: "sup") { batch in
            await seen.record(batch)
            return OrchestraSuperviseResult(
                events: [], remainingRunning: 1,
                batches: [
                    OrchestraBatchProgress(name: "explore", running: 0, completed: 2, failed: 0)
                ],
                awaitedBatch: batch, awaitedBatchComplete: true)
        }

        let call = try await post(
            [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": "nucleic_supervise", "arguments": ["batch": "explore"]],
            ], port: port, token: "sup")
        let text = call.body?["result"]?["content"]?[0]?["text"]?.stringValue
        #expect(text?.contains(#""awaited_batch":"explore""#) == true)
        #expect(text?.contains(#""awaited_batch_complete":true"#) == true)
        #expect(text?.contains(#""complete":true"#) == true)

        _ = try await post(
            [
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": ["name": "nucleic_supervise", "arguments": ["batch": "   "]],
            ], port: port, token: "sup")
        #expect(await seen.recorded == ["explore", nil])
    }

    @Test func archiveSubsessionIsSupervisorOnlyAndPassesWorkerID() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        actor CapturedWorker {
            private(set) var id: String?
            func record(_ value: String) { id = value }
        }
        let captured = CapturedWorker()
        await server.register(token: "plain") { _ in .deny(message: "n/a") }
        await server.register(token: "supervisor") { _ in .deny(message: "n/a") }
        await server.registerOrchestraArchiveSubsession(token: "supervisor") { workerID in
            await captured.record(workerID)
            return .archived(workerID: SessionID(rawValue: workerID))
        }

        let plainNames = (try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"],
            port: port, token: "plain")
            .body?["result"]?["tools"]?.arrayValue ?? []).compactMap { $0["name"]?.stringValue }
        #expect(!plainNames.contains("archive_subsession"))

        let supervisorNames = (try await post(
            ["jsonrpc": "2.0", "id": 2, "method": "tools/list"],
            port: port, token: "supervisor")
            .body?["result"]?["tools"]?.arrayValue ?? []).compactMap { $0["name"]?.stringValue }
        #expect(supervisorNames.contains("archive_subsession"))

        let call = try await post(
            [
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": [
                    "name": "archive_subsession",
                    "arguments": ["worker_id": "worker-42"],
                ],
            ], port: port, token: "supervisor")
        #expect(await captured.id == "worker-42")
        #expect(call.body?["result"]?["content"]?[0]?["text"]?.stringValue
            == #"{"archived":true,"ok":true,"worker_id":"worker-42"}"#)
    }

    /// A scope grant has to survive the wire in both shapes the supervisor can send it: riding along
    /// on a `nucleic_reply_to_worker` answer (the unblock-in-one-round-trip case), and on its own via
    /// `nucleic_update_worker` — which, like every other supervisor tool, is advertised only to a
    /// token that registered it (LOCKING §11.5).
    @Test func scopeGrantsRideOnRepliesAndOnTheStandaloneUpdateTool() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        actor Captured {
            private(set) var reply: MCPApprovalServer.OrchestraReplyToWorkerCall?
            private(set) var update: MCPApprovalServer.OrchestraUpdateWorkerCall?
            func record(reply value: MCPApprovalServer.OrchestraReplyToWorkerCall) {
                reply = value
            }
            func record(update value: MCPApprovalServer.OrchestraUpdateWorkerCall) {
                update = value
            }
        }
        let captured = Captured()
        await server.register(token: "plain") { _ in .deny(message: "n/a") }
        await server.register(token: "supervisor") { _ in .deny(message: "n/a") }
        await server.registerOrchestraReplyToWorker(token: "supervisor") { call in
            await captured.record(reply: call)
            return .ok(grantedScope: call.files)
        }
        await server.registerOrchestraUpdateWorker(token: "supervisor") { call in
            await captured.record(update: call)
            return .updated(
                workerID: SessionID(rawValue: call.workerID), files: call.files, batch: call.batch)
        }

        let plainNames = (try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"], port: port, token: "plain")
            .body?["result"]?["tools"]?.arrayValue ?? []).compactMap { $0["name"]?.stringValue }
        #expect(!plainNames.contains("nucleic_update_worker"))

        let supervisorTools = try await post(
            ["jsonrpc": "2.0", "id": 2, "method": "tools/list"], port: port, token: "supervisor")
            .body?["result"]?["tools"]?.arrayValue ?? []
        let supervisorNames = supervisorTools.compactMap { $0["name"]?.stringValue }
        #expect(supervisorNames.contains("nucleic_update_worker"))
        // The grant is optional on a reply — a supervisor that only answers a question sends neither.
        let replySchema = try #require(
            supervisorTools.first { $0["name"]?.stringValue == "nucleic_reply_to_worker" }?[
                "inputSchema"])
        #expect(replySchema["properties"]?["files"] != nil)
        #expect(replySchema["properties"]?["scope_mode"] != nil)
        let replyRequired = Set(
            (replySchema["required"]?.arrayValue ?? []).compactMap(\.stringValue))
        #expect(replyRequired == ["worker_id", "reply"])

        // A reply carrying a grant, in both file shapes `parseFileScopes` accepts.
        let replied = try await post(
            [
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": [
                    "name": "nucleic_reply_to_worker",
                    "arguments": [
                        "worker_id": "w1", "reply": "yes, go ahead",
                        "files": [
                            "bare/path.txt",
                            ["path": "Sources/mine.swift", "region": "the parser"],
                        ],
                    ],
                ],
            ], port: port, token: "supervisor")
        let replyCall = try #require(await captured.reply)
        #expect(replyCall.workerID == "w1")
        #expect(replyCall.files.map(\.path) == ["bare/path.txt", "Sources/mine.swift"])
        #expect(replyCall.files.last?.region == "the parser")
        #expect(replyCall.scopeMode == .add)  // the default when the model omits it
        // The result restates what was granted, so the supervisor sees the resulting scope.
        #expect(replied.body?["result"]?["content"]?[0]?["text"]?.stringValue?
            .contains(#""path":"Sources/mine.swift""#) == true)

        // The standalone tool, with an explicit replace and a batch move.
        let updated = try await post(
            [
                "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                "params": [
                    "name": "nucleic_update_worker",
                    "arguments": [
                        "worker_id": "w2", "scope_mode": "replace",
                        "files": [["path": "docs"]],
                        "batch": "  implement  ", "batch_purpose": "   ",
                    ],
                ],
            ], port: port, token: "supervisor")
        let updateCall = try #require(await captured.update)
        #expect(updateCall.workerID == "w2")
        #expect(updateCall.scopeMode == .replace)
        #expect(updateCall.files.map(\.path) == ["docs"])
        #expect(updateCall.batch == "implement")  // trimmed
        #expect(updateCall.batchPurpose == nil)  // blank reads as absent, not as an empty purpose
        #expect(updated.body?["result"]?["content"]?[0]?["text"]?.stringValue
            == #"{"batch":"implement","ok":true,"scope":[{"path":"docs"}],"worker_id":"w2"}"#)

        // Unregistered, the tool refuses rather than 404ing the supervisor into a retry loop.
        let refused = try await post(
            [
                "jsonrpc": "2.0", "id": 5, "method": "tools/call",
                "params": [
                    "name": "nucleic_update_worker", "arguments": ["worker_id": "w3"],
                ],
            ], port: port, token: "plain")
        #expect(refused.body?["result"]?["content"]?[0]?["text"]?.stringValue?
            .contains("not enabled") == true)
    }

    /// The whole point of `nucleic_ask_user`: a NON-Claude provider gets a real question round-trip.
    /// Driven exactly as Codex/Grok drive it — through the shared platform-tool runtime, with the
    /// backend's own `ApprovalCoordinator` — this pins the mechanism end to end: the tool call raises an
    /// approval whose `toolName` is `AskUserQuestion` (so every existing question surface renders it),
    /// resolving that approval with the user's picks in `updatedInput` unblocks the call, and the
    /// answers come back to the model. It also pins that the question is NOT auto-approvable.
    @Test func askUserRoundTripsThroughApprovalsForANonClaudeProvider() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        // One coordinator shared by the provider backend and the nested runtime — the seam that makes
        // this work on Codex/Grok, where `respond(to:)` resolves against exactly this instance.
        let approvals = ApprovalCoordinator()
        let runtime = ToolRuntimeHarness(approvals: approvals)
        let requests = AskUserRequestLog()
        let run = RunSpec(
            sessionID: SessionID(rawValue: "codex-asks"), worktree: "/repo",
            prompt: AgentInput(parts: []),
            // Auto-approve ON: a question must still reach the human, never be auto-answered.
            autoApprove: true)
        await runtime.configurePlatformToolRuntime(for: run) { kind, _ in
            if case .approvalRequested(let request) = kind {
                Task { await requests.record(request) }
            }
        }
        await runtime.registerNucleicTools(on: server, token: "codex-token", run: run)

        // The agent asks. This call blocks until the user answers, so drive it from its own task.
        let call = Task {
            try await self.post(
                [
                    "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                    "params": [
                        "name": "nucleic_ask_user",
                        "arguments": [
                            "questions": [
                                [
                                    "question": "Which transport?", "header": "Transport",
                                    "options": [["label": "Tailnet"], ["label": "Loopback"]],
                                ]
                            ]
                        ],
                    ],
                ], port: port, token: "codex-token")
        }

        // The question surfaced as an approval the existing UI knows how to render.
        let request = try #require(await requests.firstRequest(withinMs: 5000))
        #expect(request.toolName == AskUserQuestion.toolName)
        let parsed = try #require(AskUserQuestion.questions(from: request.input))
        #expect(parsed.first?.question == "Which transport?")
        #expect(parsed.first?.options.map(\.label) == ["Tailnet", "Loopback"])

        // The user picks an option; the answer rides back in `updatedInput`, as the Claude CLI expects.
        let outcome = await approvals.resolve(
            request.id,
            .allow(
                updatedInput: AskUserQuestion.updatedInput(
                    original: request.input, selections: ["Which transport?": ["Tailnet"]])),
            by: "test-device")
        #expect(outcome != .unknownID)

        let text = try await call.value.body?["result"]?["content"]?[0]?["text"]?.stringValue
        #expect(text == #"{"answered":[{"labels":["Tailnet"],"question":"Which transport?"}],"answers":{"Which transport?":"Tailnet"},"ok":true}"#)
    }

    /// Dismissing the card tells the agent to proceed on its own judgment rather than leaving it stuck.
    @Test func askUserReportsDeclinedWhenTheUserDenies() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        let approvals = ApprovalCoordinator()
        let runtime = ToolRuntimeHarness(approvals: approvals)
        let requests = AskUserRequestLog()
        let run = RunSpec(
            sessionID: SessionID(rawValue: "codex-denies"), worktree: "/repo",
            prompt: AgentInput(parts: []))
        await runtime.configurePlatformToolRuntime(for: run) { kind, _ in
            if case .approvalRequested(let request) = kind {
                Task { await requests.record(request) }
            }
        }
        await runtime.registerNucleicTools(on: server, token: "deny-token", run: run)

        let call = Task {
            try await self.post(
                [
                    "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                    "params": [
                        "name": "nucleic_ask_user",
                        "arguments": [
                            "questions": [
                                ["question": "Go?", "options": [["label": "Yes"], ["label": "No"]]]
                            ]
                        ],
                    ],
                ], port: port, token: "deny-token")
        }

        let request = try #require(await requests.firstRequest(withinMs: 5000))
        _ = await approvals.resolve(request.id, .deny(reason: nil), by: "test-device")

        let text = try await call.value.body?["result"]?["content"]?[0]?["text"]?.stringValue
        #expect(text?.contains(#""declined":true"#) == true)
        #expect(text?.contains("best judgment") == true)
    }

    @Test func providerNeutralRuntimeAdvertisesCompletePlatformToolSurface() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        let runtime = ToolRuntimeHarness(
            containerManager: ContainerManager(), macVMManager: MacVMManager())
        let run = RunSpec(
            sessionID: SessionID(rawValue: "codex-platform-tools"), worktree: "/repo",
            prompt: AgentInput(parts: []), allowHostExec: true, allowMacVMExec: true,
            allowMacVMComputer: true, allowLinuxVMExec: true, allowLinuxVMComputer: true,
            allowAgentContainers: true)
        await runtime.registerPlatformTools(on: server, token: "control-token", run: run)

        let listed = try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"],
            port: port, token: "control-token")
        let names = Set((listed.body?["result"]?["tools"]?.arrayValue ?? [])
            .compactMap { $0["name"]?.stringValue })
        #expect(names.isSuperset(of: [
            "copy_artifact", "host_exec", "mac_vm_exec", "mac_vm_computer", "mac_vm_control",
            "linux_vm_exec", "linux_vm_computer", "linux_vm_control", "linux_container",
        ]))
    }

    @Test func advertisesAndServesCopyArtifactOnlyWhenRegistered() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        await server.register(token: "plain") { _ in .deny(message: "n/a") }
        let plainList = try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"], port: port, token: "plain")
        let plainNames = (plainList.body?["result"]?["tools"]?.arrayValue ?? [])
            .compactMap { $0["name"]?.stringValue }
        #expect(!plainNames.contains("copy_artifact"))

        await server.registerCopyArtifact(token: "copy") { call in
            #expect(call.source == "/tmp/output.xcresult")
            #expect(call.destination == "artifacts/output.xcresult")
            return .copied(
                source: call.source, destination: "/repo/\(call.destination)", byteCount: 42)
        }
        let listed = try await post(
            ["jsonrpc": "2.0", "id": 2, "method": "tools/list"], port: port, token: "copy")
        let names = (listed.body?["result"]?["tools"]?.arrayValue ?? [])
            .compactMap { $0["name"]?.stringValue }
        #expect(names.contains("copy_artifact"))

        let response = try await post(
            [
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": [
                    "name": "copy_artifact",
                    "arguments": [
                        "source": "/tmp/output.xcresult",
                        "destination": "artifacts/output.xcresult",
                    ],
                ],
            ], port: port, token: "copy")
        #expect(response.body?["result"]?["content"]?[0]?["text"]?.stringValue
            == #"{"bytes":42,"destination":"/repo/artifacts/output.xcresult","ok":true,"source":"/tmp/output.xcresult"}"#)
    }

    @Test func everyMacVMToolTellsTheAgentToFreeTheVMWhenIdle() async throws {
        // macOS guests are hard-capped (`MacVMSettings.maxConcurrentVMs`), so an agent parking an
        // idle VM starves every other agent's boot. The duty therefore rides on EVERY macOS-VM tool
        // description — the agent must see it wherever it touches the VM, not only if it happens to
        // read `mac_vm_control`. Linux VMs have no such cap, so their tools must NOT carry it.
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        let runtime = ToolRuntimeHarness(
            containerManager: ContainerManager(), macVMManager: MacVMManager())
        let run = RunSpec(
            sessionID: SessionID(rawValue: "vm-idle-duty"), worktree: "/repo",
            prompt: AgentInput(parts: []), allowHostExec: true, allowMacVMExec: true,
            allowMacVMComputer: true, allowLinuxVMExec: true, allowLinuxVMComputer: true,
            allowAgentContainers: true)
        await runtime.registerPlatformTools(on: server, token: "idle-duty", run: run)

        let listed = try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"],
            port: port, token: "idle-duty")
        var descriptions: [String: String] = [:]
        for tool in listed.body?["result"]?["tools"]?.arrayValue ?? [] {
            guard let name = tool["name"]?.stringValue,
                let description = tool["description"]?.stringValue
            else { continue }
            descriptions[name] = description
        }
        let notice = MCPApprovalServer.macVMFreeWhenIdleNotice
        for name in [
            "mac_vm_exec", "mac_vm_computer", "mac_vm_computer_batch", "mac_vm_control",
            "mac_vm_clear_notifications", "mac_vm_request_operator",
        ] {
            #expect(descriptions[name]?.contains(notice) == true, "\(name) omits the free-when-idle duty")
        }
        for name in [
            "linux_vm_exec", "linux_vm_computer", "linux_vm_computer_batch", "linux_vm_control",
        ] {
            #expect(descriptions[name]?.contains(notice) == false, "\(name) borrowed the macOS cap prose")
        }
        // The Linux lifecycle tool says the opposite out loud, so the agent doesn't infer the cap.
        #expect(descriptions["linux_vm_control"]?.contains("NOT capped the way macOS VMs are") == true)
        // …while still naming the host-wide total it does share with macOS guests.
        #expect(descriptions["linux_vm_control"]?.contains("only the host's total VM limit") == true)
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

    @Test func vmExecAdvertisesAndRoutesLongRunningLaunches() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        await server.registerMacVMExec(token: "vm") { call in
            #expect(call.command == "npm run dev")
            #expect(call.reason == "browser testing needs the macOS GUI")
            #expect(call.longRunning)
            return .started(pid: 4321, logPath: "/tmp/nucleic-vm-exec-test.log")
        }

        let listed = try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"], port: port, token: "vm")
        let tool = try #require((listed.body?["result"]?["tools"]?.arrayValue ?? []).first {
            $0["name"]?.stringValue == "mac_vm_exec"
        })
        #expect(tool["inputSchema"]?["properties"]?["long_running"]?["type"]?.stringValue
            == "boolean")
        #expect(tool["description"]?.stringValue?.contains("MUST run that cleanup command") == true)

        let response = try await post(
            [
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": [
                    "name": "mac_vm_exec",
                    "arguments": [
                        "command": "npm run dev",
                        "reason": "browser testing needs the macOS GUI",
                        "long_running": true,
                    ],
                ],
            ], port: port, token: "vm")
        let text = response.body?["result"]?["content"]?[0]?["text"]?.stringValue
        #expect(text?.contains(#""long_running":true"#) == true)
        #expect(text?.contains(#""pid":4321"#) == true)
        #expect(text?.contains(#""cleanup_command":"kill -TERM -4321""#) == true)
    }

    @Test func advertisesAndServesMonitorOnlyWhenRegistered() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        // Token without a monitor handler: tool is hidden, and a direct call is refused.
        await server.register(token: "plain") { _ in .deny(message: "n/a") }
        let plainList = try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"], port: port, token: "plain")
        let plainNames = (plainList.body?["result"]?["tools"]?.arrayValue ?? [])
            .compactMap { $0["name"]?.stringValue }
        #expect(!plainNames.contains("nucleic_monitor"))

        let refused = try await post(
            [
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": ["name": "nucleic_monitor", "arguments": ["command": "tail -f log"]],
            ], port: port, token: "plain")
        #expect(refused.body?["result"]?["content"]?[0]?["text"]?.stringValue
            == "Monitoring is not available in this session.")

        // Token with a monitor handler: tool is advertised and the args thread through untouched.
        await server.register(token: "mon") { _ in .deny(message: "n/a") }
        await server.registerMonitor(token: "mon") { call in
            #expect(call.command == "tail -f build.log")
            #expect(call.description == "build log")
            #expect(call.timeoutMs == 60000)
            #expect(call.persistent == true)
            return "Monitor armed (mon-1)."
        }
        let monList = try await post(
            ["jsonrpc": "2.0", "id": 3, "method": "tools/list"], port: port, token: "mon")
        let monNames = (monList.body?["result"]?["tools"]?.arrayValue ?? [])
            .compactMap { $0["name"]?.stringValue }
        #expect(monNames.contains("nucleic_monitor"))

        let call = try await post(
            [
                "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                "params": [
                    "name": "nucleic_monitor",
                    "arguments": [
                        "command": "tail -f build.log",
                        "description": "build log",
                        "timeout_ms": 60000,
                        "persistent": true,
                    ],
                ],
            ], port: port, token: "mon")
        #expect(call.status == 200)
        #expect(call.body?["result"]?["content"]?[0]?["text"]?.stringValue == "Monitor armed (mon-1).")
    }

    @Test func monitorToolParsesWebSocketSource() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        await server.register(token: "mon") { _ in .deny(message: "n/a") }
        await server.registerMonitor(token: "mon") { call in
            // A `ws` source threads url + protocols through and leaves `command` empty.
            #expect(call.command.isEmpty)
            #expect(call.wsURL == "wss://events.example.com/stream")
            #expect(call.wsProtocols == ["v1", "v2"])
            #expect(call.description == "deploy events")
            return "Monitor armed (mon-1)."
        }

        // The `ws` object schema is advertised on the tool.
        let list = try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"], port: port, token: "mon")
        let monitor = (list.body?["result"]?["tools"]?.arrayValue ?? [])
            .first { $0["name"]?.stringValue == "nucleic_monitor" }
        #expect(monitor?["inputSchema"]?["properties"]?["ws"]?["properties"]?["url"] != nil)

        let call = try await post(
            [
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": [
                    "name": "nucleic_monitor",
                    "arguments": [
                        "ws": [
                            "url": "wss://events.example.com/stream",
                            "protocols": ["v1", "v2"],
                        ],
                        "description": "deploy events",
                    ],
                ],
            ], port: port, token: "mon")
        #expect(call.status == 200)
        #expect(call.body?["result"]?["content"]?[0]?["text"]?.stringValue == "Monitor armed (mon-1).")
    }

    @Test func advertisesAndServesMacVMOperatorOnlyWhenRegistered() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        // Token without an operator handler: tool is hidden, and a direct call is refused.
        await server.register(token: "plain") { _ in .deny(message: "n/a") }
        let plainList = try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"], port: port, token: "plain")
        let plainNames = (plainList.body?["result"]?["tools"]?.arrayValue ?? [])
            .compactMap { $0["name"]?.stringValue }
        #expect(!plainNames.contains("mac_vm_request_operator"))

        let refused = try await post(
            [
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": [
                    "name": "mac_vm_request_operator",
                    "arguments": ["instructions": "solve the captcha", "reason": "a human is needed"],
                ],
            ], port: port, token: "plain")
        #expect(refused.body?["result"]?["content"]?[0]?["text"]?.stringValue
            == #"{"denied":true,"message":"The macOS VM is not enabled."}"#)

        // Token with an operator handler: tool is advertised and routed to the handler; the reply's
        // {completed, note} shape threads back to the agent.
        await server.register(token: "vm") { _ in .deny(message: "n/a") }
        await server.registerMacVMOperator(token: "vm") { call in
            #expect(call.instructions == "solve the captcha in the Safari window")
            #expect(call.reason == "the login shows a CAPTCHA only a human can solve")
            return .resolved(completed: true, note: "done, logged in")
        }
        let vmList = try await post(
            ["jsonrpc": "2.0", "id": 3, "method": "tools/list"], port: port, token: "vm")
        let vmNames = (vmList.body?["result"]?["tools"]?.arrayValue ?? [])
            .compactMap { $0["name"]?.stringValue }
        #expect(vmNames.contains("mac_vm_request_operator"))

        let call = try await post(
            [
                "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                "params": [
                    "name": "mac_vm_request_operator",
                    "arguments": [
                        "instructions": "solve the captcha in the Safari window",
                        "reason": "the login shows a CAPTCHA only a human can solve",
                    ],
                ],
            ], port: port, token: "vm")
        #expect(call.status == 200)
        let text = call.body?["result"]?["content"]?[0]?["text"]?.stringValue
        #expect(text == #"{"completed":true,"note":"done, logged in"}"#)
    }

    /// The reply's wire JSON: a denial and a resolved outcome each serialize to the shape the agent reads.
    @Test func macVMOperatorReplyWireJSON() {
        #expect(MCPApprovalServer.MacVMOperatorReply.denied(message: "no").wireJSON()
            == #"{"denied":true,"message":"no"}"#)
        #expect(MCPApprovalServer.MacVMOperatorReply.resolved(completed: false, note: "gave up").wireJSON()
            == #"{"completed":false,"note":"gave up"}"#)
    }

    /// `mac_vm_computer_batch` is hidden until a handler is registered; once registered, a call's
    /// `steps` array is parsed into ordered ``MacVMComputerCall``s (with the batch options), and the
    /// per-step outcomes render as a text log plus one image content block per screenshot returned.
    @Test func advertisesAndServesMacVMComputerBatchOnlyWhenRegistered() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        // Token without a batch handler: tool is hidden, and a direct call is refused.
        await server.register(token: "plain") { _ in .deny(message: "n/a") }
        let plainList = try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"], port: port, token: "plain")
        let plainNames = (plainList.body?["result"]?["tools"]?.arrayValue ?? [])
            .compactMap { $0["name"]?.stringValue }
        #expect(!plainNames.contains("mac_vm_computer_batch"))

        let refused = try await post(
            [
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": [
                    "name": "mac_vm_computer_batch",
                    "arguments": ["steps": [["action": "screenshot"]]],
                ],
            ], port: port, token: "plain")
        #expect(refused.body?["result"]?["content"]?[0]?["text"]?.stringValue
            == #"{"denied":true,"message":"VM computer-use is not enabled."}"#)

        // Token with a batch handler: the tool is advertised, and the `steps` array + options thread
        // through to the handler in order.
        await server.register(token: "vm") { _ in .deny(message: "n/a") }
        await server.registerMacVMComputerBatch(token: "vm") { call in
            #expect(call.steps.count == 2)
            #expect(call.steps[0].action == "left_click")
            #expect(call.steps[0].x == 10)
            #expect(call.steps[0].y == 20)
            #expect(call.steps[1].action == "type")
            #expect(call.steps[1].text == "hi")
            #expect(call.stopOnError == false)
            #expect(call.screenshotEachStep == true)
            #expect(call.stepDelayMs == 50)
            return .ran(
                steps: [
                    .init(index: 0, action: "left_click", summary: "clicked", imageBase64: "AAA", failed: false),
                    .init(index: 1, action: "type", summary: "typed hi", imageBase64: "BBB", failed: false),
                ],
                stoppedAtError: false)
        }
        let vmList = try await post(
            ["jsonrpc": "2.0", "id": 3, "method": "tools/list"], port: port, token: "vm")
        let vmTools = vmList.body?["result"]?["tools"]?.arrayValue ?? []
        let vmNames = vmTools.compactMap { $0["name"]?.stringValue }
        #expect(vmNames.contains("mac_vm_computer_batch"))
        // The schema advertises `steps` as an array whose items carry an `action` field.
        let batchTool = vmTools.first { $0["name"]?.stringValue == "mac_vm_computer_batch" }
        #expect(batchTool?["inputSchema"]?["properties"]?["steps"]?["type"]?.stringValue == "array")
        #expect(batchTool?["inputSchema"]?["required"]?[0]?.stringValue == "steps")

        let call = try await post(
            [
                "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                "params": [
                    "name": "mac_vm_computer_batch",
                    "arguments": [
                        "steps": [
                            ["action": "left_click", "x": 10, "y": 20],
                            ["action": "type", "text": "hi"],
                        ],
                        "stop_on_error": false,
                        "screenshot_each_step": true,
                        "step_delay_ms": 50,
                    ],
                ],
            ], port: port, token: "vm")
        #expect(call.status == 200)
        let content = call.body?["result"]?["content"]?.arrayValue ?? []
        // First block is the ordered text log; both step screenshots follow as image blocks.
        let log = content.first?["text"]?.stringValue ?? ""
        #expect(log.contains("step 0 [left_click] ok: clicked"))
        #expect(log.contains("step 1 [type] ok: typed hi"))
        let images = content.filter { $0["type"]?.stringValue == "image" }
        #expect(images.count == 2)
        #expect(images.first?["data"]?.stringValue == "AAA")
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

    @Test func unknownMethodIsRPCError() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }
        await server.register(token: "t") { _ in .deny(message: "n/a") }

        let response = try await post(
            ["jsonrpc": "2.0", "id": 9, "method": "resources/list"], port: port, token: "t")
        #expect(response.status == 200)
        #expect(response.body?["error"]?["code"]?.intValue == -32601)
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

    /// Like ``unixRequest`` but an SSE-eliciting `tools/call`: keep-alive request (no
    /// `Connection: close`) with `Accept: text/event-stream`, so the server answers as a stream and
    /// closes the connection itself (`respondStreamingToolCall`). Reads to EOF; returns the raw text.
    func unixSSEToolCall(
        socketPath: String, token: String, id: Int
    ) async throws -> String {
        let body: JSONValue = [
            "jsonrpc": "2.0", "id": .number(Double(id)), "method": "tools/call",
            "params": [
                "name": "approve",
                "arguments": [
                    "tool_name": "Bash", "input": ["command": "true"],
                    "tool_use_id": .string("t\(id)"),
                ],
            ],
        ]
        let bodyData = try body.encodedData()
        var head = "POST /mcp HTTP/1.1\r\nHost: nucleic\r\n"
        head += "Content-Type: application/json\r\n"
        head += "Accept: application/json, text/event-stream\r\n"
        head += "Authorization: Bearer \(token)\r\n"
        head += "Content-Length: \(bodyData.count)\r\n\r\n"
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
                cont.resume(returning: String(decoding: received, as: UTF8.self))
            }
        }
    }

    @Test func unixSocketSurvivesSSECloseReceiveRace() async throws {
        // Regression for the "container stdio transport stalled" lockup. An SSE-streamed
        // `tools/call` closes its connection server-side mid-serve-loop
        // (`respondStreamingToolCall` → `conn.close()`), racing the loop's next `receive`. The old
        // `UnixSocketByteConn.close()` released the fd NUMBER immediately, so that racing receive
        // could issue a blocking read(2) on a *recycled* descriptor — parking a global-queue thread
        // forever on (and stealing bytes from) whatever unrelated stream inherited the number:
        // another session's MCP socket, a container's stdout vsock channel. Zombie threads/reads
        // accumulated until every container session stalled at once. Now `close()` only shuts the
        // socket down (the fd is released at deinit, pinned by any in-flight block), so a straggler
        // read gets EOF and fresh connections keep serving. Each round does an SSE call and then
        // IMMEDIATELY dials a new connection — the window where fd-number reuse was likeliest;
        // under the old code this loop wedged (stolen request bytes → the client never gets EOF).
        let socket = "/tmp/nuc-sse-\(UUID().uuidString.prefix(8)).sock"
        let server = MCPApprovalServer()
        _ = try await server.start(unixSocketPath: socket)
        defer { Task { await server.stop() } }
        // An instant decision: the faster the handler, the wider the old close-vs-receive race.
        await server.register(token: "sse") { _ in .deny(message: "n/a") }

        for round in 0..<10 {
            let sse = try await unixSSEToolCall(socketPath: socket, token: "sse", id: round)
            #expect(sse.contains("text/event-stream"), "round \(round): \(sse)")
            // The decision rides as a JSON-stringified object inside the MCP text content block,
            // so in the raw SSE bytes its quotes arrive escaped.
            #expect(sse.contains(#"\"behavior\":\"deny\""#), "round \(round): \(sse)")
            let follow = try await unixRequest(
                socketPath: socket, route: "/mcp", token: "sse",
                body: ["jsonrpc": "2.0", "id": 1, "method": "initialize"])
            #expect(follow.status == 200, "round \(round)")
            #expect(
                follow.body?["result"]?["serverInfo"]?["name"]?.stringValue == "nucleic-approval",
                "round \(round)")
        }
    }

    @Test func unixSocketStartSelfHealsAfterFileRemoved() async throws {
        // The core self-heal: the shared control server is long-lived, so if its socket file is
        // unlinked out from under it (a `/tmp`-style reaper, a container teardown), the next session's
        // `start(unixSocketPath:)` must REBIND rather than trust the dead first bind forever — the
        // sticky early-return used to brick every session in the container until an app restart.
        let socket = "/tmp/nuc-heal-\(UUID().uuidString.prefix(8)).sock"
        let server = MCPApprovalServer()
        defer { Task { await server.stop() } }

        _ = try await server.start(unixSocketPath: socket)
        #expect(await server.isUnixSocketListening(atPath: socket))
        var st0 = stat()
        #expect(stat(socket, &st0) == 0)

        // Unlink the socket, mimicking the desync that used to be permanent.
        try FileManager.default.removeItem(atPath: socket)
        #expect(!(await server.isUnixSocketListening(atPath: socket)))  // desync is detected

        // Re-calling start (what the next session's ensureRunning→start does) rebinds a fresh node.
        let rebound = try await server.start(unixSocketPath: socket)
        #expect(rebound == socket)
        #expect(await server.isUnixSocketListening(atPath: socket))
        #expect(FileManager.default.fileExists(atPath: socket))
        var st1 = stat()
        #expect(stat(socket, &st1) == 0)
        #expect(st1.st_ino != st0.st_ino)  // a fresh socket node, not the removed one

        // And it actually serves MCP again over the rebound socket.
        await server.register(token: "htok") { _ in .deny(message: "n/a") }
        let resp = try await unixRequest(
            socketPath: socket, route: "/mcp", token: "htok",
            body: ["jsonrpc": "2.0", "id": 1, "method": "initialize"])
        #expect(resp.status == 200)
        #expect(resp.body?["result"]?["serverInfo"]?["name"]?.stringValue == "nucleic-approval")
    }

    @Test func tcpStartSelfHealsAfterListenerDeath() async throws {
        // The TCP mirror of the unix-socket self-heal: on the default (non-vsock) transport, the
        // shared control-container server serves every session over ONE long-lived TCP bind. If
        // that listener dies post-`.ready` (network-stack `.failed`, an out-from-under cancel),
        // the next session's `start(host:)` must REBIND rather than return the corpse's stale
        // port — which the session baked into an unreachable MCP config, the claude CLI failed
        // with "MCP tool mcp__nucleic__approve … not found. Available MCP tools: none", and every
        // subsequent conversation in the container inherited until an app restart.
        let server = MCPApprovalServer()
        defer { Task { await server.stop() } }

        let port0 = try await server.start(host: "127.0.0.1")
        #expect(port0 != 0)

        // Kill the listener out from under the cached bind, then wait for the state watcher to
        // invalidate the cache (listener/port cleared → the desync is detected, not trusted).
        await server.debugCancelTCPListenerOutFromUnder()
        var tries = 0
        while await server.port != 0 && tries < 200 {
            try await Task.sleep(for: .milliseconds(10))
            tries += 1
        }
        #expect(await server.port == 0)

        // Re-calling start (what the next session's run loop does) binds a fresh, reachable port…
        let port1 = try await server.start(host: "127.0.0.1")
        #expect(port1 != 0)

        // …and actually serves MCP again on it.
        await server.register(token: "healtok") { _ in .deny(message: "n/a") }
        let resp = try await post(
            .object(["jsonrpc": .string("2.0"), "id": .number(1), "method": .string("initialize")]),
            port: port1, token: "healtok")
        #expect(resp.status == 200)
        #expect(resp.body?["result"]?["serverInfo"]?["name"]?.stringValue == "nucleic-approval")
    }

    @Test func tcpStartRebindsWiderForWildcardAndKeepsWildcardForLoopback() async throws {
        // A cached loopback bind can't serve a containerized child (which reaches the host over
        // the VM gateway), so a `0.0.0.0` request must rebind wider; the reverse — a loopback
        // request landing on a live wildcard bind — keeps the existing bind (wildcard serves
        // loopback), so the shared server never churns ports on ordinary reuse.
        let server = MCPApprovalServer()
        defer { Task { await server.stop() } }

        _ = try await server.start(host: "127.0.0.1")
        #expect(await server.boundTCPHost == "127.0.0.1")

        let wildcardPort = try await server.start(host: "0.0.0.0")
        #expect(wildcardPort != 0)
        #expect(await server.boundTCPHost == "0.0.0.0")

        let loopbackPort = try await server.start(host: "127.0.0.1")
        #expect(loopbackPort == wildcardPort)  // wildcard already serves loopback — no rebind
        #expect(await server.boundTCPHost == "0.0.0.0")
    }

    // MARK: - ApprovalServerRegistry (container-scoped shared server)

    @Test func registrySharesOneServerPerContainer() async {
        let registry = ApprovalServerRegistry()
        let a1 = await registry.server(for: "nucleic-control")
        let a2 = await registry.server(for: "nucleic-control")
        let b = await registry.server(for: "nucleic-control-claude")
        #expect(a1 === a2)  // same container → the same shared, token-multiplexed server
        #expect(a1 !== b)  // different container → its own server
        await registry.teardown(containerName: "nucleic-control")
        let a3 = await registry.server(for: "nucleic-control")
        #expect(a3 !== a1)  // torn down → a fresh server next time
    }

    @Test func controlSocketPathIsShortStableAndOffTmp() {
        // Under the run's data root (a test run always has one: `scripts/lib/run-tests.sh` makes a
        // short throwaway root, the data-root seam routes `run/` through `NucleicPaths`): the socket
        // is `<root>/run/<name>.sock`, under the AF_UNIX `sun_path` cap, and stable per name.
        let path = ApprovalServerRegistry.controlSocketPath(for: "nucleic-control-claude")
        #expect(path == NucleicPaths.runDirectory.path + "/nucleic-control-claude.sock")
        #expect(path.hasSuffix("/run/nucleic-control-claude.sock"))
        #expect(path.utf8.count < 104)  // AF_UNIX sun_path cap
        // Stable per logical container name, so the server and the relay always agree where to meet.
        #expect(path == ApprovalServerRegistry.controlSocketPath(for: "nucleic-control-claude"))
        // Every shared control container's sockets (control and token proxy) fit under this root.
        for name in ContainerManager.allSharedControlContainerNames {
            for socket in [
                ApprovalServerRegistry.controlSocketPath(for: name),
                ApprovalServerRegistry.proxySocketPath(for: name),
            ] {
                #expect(socket.utf8.count < 104, "\(socket) exceeds the AF_UNIX sun_path cap")
            }
        }
        // The DEFAULT root (no override): `<Application Support>/Nucleic`, spelled here as
        // `NucleicPaths.dataRoot` spells it, given to the path only through the task-local seam.
        // App-owned runtime dir, NOT `/tmp` — the OS can reap `/tmp` out from under a long-lived
        // listener, which used to permanently brick the shared control server.
        let defaultRoot = (FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true))
            .appendingPathComponent("Nucleic", isDirectory: true)
        let defaultPath = NucleicPaths.$testDataRoot.withValue(defaultRoot) {
            ApprovalServerRegistry.controlSocketPath(for: "nucleic-control-claude")
        }
        #expect(defaultPath.hasSuffix("/Nucleic/run/nucleic-control-claude.sock"))
        #expect(!defaultPath.hasPrefix("/tmp/"))
        #expect(!defaultPath.hasPrefix("/private/tmp/"))
        #expect(defaultPath.utf8.count < 104)  // AF_UNIX sun_path cap
    }

    // MARK: - Cancellation propagation into in-flight handler tasks

    /// A latch the suspended-handler tests poll: `trip()` marks the event, `tripped(within:)`
    /// waits (bounded) for it.
    /// The user tapping **Skip** on a still-running host/VM exec card abandons the *wait*: the
    /// in-flight handler is left to run, and the tool call returns a synthetic "skipped" reply so the
    /// agent stops blocking on the (apparently stuck) command. Here the handler parks far longer than
    /// the test — Skip must return promptly with the skipped message, not wait for the park to end,
    /// and the parked handler's eventual reply must be discarded. Skip is sent with the fully-qualified
    /// tool name (as the app's control path does), exercising the normalization back to the bare
    /// `tools/call` name.
    @Test func skipAbandonsStuckHostExecCall() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        let started = HandlerProbe()
        await server.registerHostExec(token: "htok") { _ in
            await started.trip()  // the Skip waiter is registered before the handler body runs
            try? await Task.sleep(for: .seconds(60))  // simulate a stuck host command
            return .ran(exitCode: 0, stdout: "finished late", stderr: "")
        }

        async let response = post(
            [
                "jsonrpc": "2.0", "id": 9, "method": "tools/call",
                "params": [
                    "name": "host_exec",
                    "arguments": ["command": "sleep 999", "reason": "needs the host toolchain"],
                ],
            ], port: port, token: "htok")

        #expect(await started.tripped())  // handler running ⇒ its Skip waiter is registered
        await server.skipToolCall(name: "mcp__nucleic__host_exec", command: "sleep 999")

        let call = try await response
        #expect(call.status == 200)
        let text = call.body?["result"]?["content"]?[0]?["text"]?.stringValue
        #expect(text?.contains("skipped this call") == true)
        #expect(text?.contains(#""denied":true"#) == true)
        #expect(text?.contains("finished late") != true)  // parked handler's late reply is discarded
    }

    /// Skipping a name/command that matches no in-flight call is a harmless no-op — Skip is always
    /// safe to send, even after the call finished or for a fingerprint that never ran.
    @Test func skipWithNoMatchingCallIsNoOp() async throws {
        let server = MCPApprovalServer()
        _ = try await server.start()
        defer { Task { await server.stop() } }
        await server.skipToolCall(name: "mcp__nucleic__mac_vm_exec", command: "nothing is running")
    }

    /// Records the `batch` argument each `nucleic_supervise` call arrived with, so a test can assert
    /// what the server parsed out of the tool arguments (including a blank one normalizing to nil).
    private actor AwaitedBatchLog {
        private(set) var recorded: [String?] = []
        func record(_ batch: String?) { recorded.append(batch) }
    }

    /// Collects the `approvalRequested` events a run emits, so a test can grab the question card the
    /// `nucleic_ask_user` handler raised and resolve it the way a user's answer would.
    private actor AskUserRequestLog {
        private var requests: [ApprovalRequest] = []
        func record(_ request: ApprovalRequest) { requests.append(request) }
        func firstRequest(withinMs timeout: Int) async -> ApprovalRequest? {
            var elapsed = 0
            while requests.isEmpty && elapsed < timeout {
                try? await Task.sleep(for: .milliseconds(10))
                elapsed += 10
            }
            return requests.first
        }
    }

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

    /// Unregistering one token must not disturb ANOTHER token's in-flight call on the same shared
    /// server — per-session teardown, not collective punishment.
    @Test func unregisterLeavesOtherTokensHandlersRunning() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        let victimStarted = HandlerProbe()
        let victimCancelled = HandlerProbe()
        await registerParkingWorkerHandler(
            on: server, token: "dying", started: victimStarted, cancelled: victimCancelled)
        let survivorStarted = HandlerProbe()
        let survivorCancelled = HandlerProbe()
        await registerParkingWorkerHandler(
            on: server, token: "living", started: survivorStarted, cancelled: survivorCancelled)

        let body: JSONValue = [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": [
                "name": "nucleic_worker", "arguments": ["task": "t", "prompt": "p"],
            ],
        ]
        let dyingCall = Task { try await self.post(body, port: port, token: "dying") }
        let livingCall = Task { try await self.post(body, port: port, token: "living") }
        #expect(await victimStarted.tripped())
        #expect(await survivorStarted.tripped())

        await server.unregister(token: "dying")
        #expect(await victimCancelled.tripped())
        _ = try await dyingCall.value
        // The other session's parked call is untouched by its neighbor's teardown.
        #expect(!(await survivorCancelled.tripped(withinMs: 250)))

        // Cleanup: unwind the survivor so nothing outlives the test.
        await server.unregister(token: "living")
        _ = try await livingCall.value
    }

    /// Connect a raw `AF_UNIX` client to the server's socket. Returns the connected fd (< 0 on
    /// failure); the caller owns closing it — which is the point: these tests hang up mid-call.
    private func unixConnect(socketPath: String) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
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
            close(fd)
            return -1
        }
        return fd
    }

    /// When the CLIENT vanishes mid-call — a killed supervisor's `claude` process taking its
    /// connection with it — the dropped connection must cancel the in-flight handler task: the
    /// response is undeliverable and a parked `nucleic_worker` spawn must die with its caller.
    @Test func connectionCloseCancelsInFlightHandlerTask() async throws {
        let socket = "/tmp/nuc-cxl-\(UUID().uuidString.prefix(8)).sock"
        let server = MCPApprovalServer()
        _ = try await server.start(unixSocketPath: socket)
        defer { Task { await server.stop() } }

        let started = HandlerProbe()
        let cancelled = HandlerProbe()
        await registerParkingWorkerHandler(
            on: server, token: "orch", started: started, cancelled: cancelled)

        // Raw client: send the tools/call, but NEVER read the response — then hang up.
        let request: JSONValue = [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": [
                "name": "nucleic_worker", "arguments": ["task": "scan", "prompt": "check it"],
            ],
        ]
        let bodyData = try request.encodedData()
        var head = "POST /mcp HTTP/1.1\r\nHost: nucleic\r\nContent-Type: application/json\r\n"
        head += "Authorization: Bearer orch\r\n"
        head += "Content-Length: \(bodyData.count)\r\n\r\n"
        let payload = Data(head.utf8) + bodyData

        let fd = unixConnect(socketPath: socket)
        #expect(fd >= 0)
        payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var off = 0
            while off < raw.count {
                let n = write(fd, base + off, raw.count - off)
                if n > 0 { off += n } else { break }
            }
        }
        #expect(await started.tripped())  // the call is suspended inside the handler

        close(fd)  // the supervisor died; its connection drops mid-call
        #expect(await cancelled.tripped())  // …and cancellation reached the parked handler
    }

    /// Concurrent `start(host:)` calls on the SAME shared server (the default once sessions share a
    /// control-container server) must all observe the real bound port — never the half-initialized
    /// `0` that the pre-fix reentrancy race could return, which baked an unreachable `:0` endpoint
    /// into a racing session's MCP config and stalled it. All callers must agree on one non-zero port.
    @Test func concurrentStartsAllReturnTheBoundPort() async throws {
        let server = MCPApprovalServer()
        let ports = await withTaskGroup(of: UInt16?.self) { group in
            for _ in 0..<8 {
                group.addTask { try? await server.start(host: "127.0.0.1") }
            }
            var seen: [UInt16] = []
            for await p in group { if let p { seen.append(p) } }
            return seen
        }
        await server.stop()
        #expect(ports.count == 8)  // every start resolved (none threw)
        #expect(!ports.contains(0))  // none got the racy port 0
        #expect(Set(ports).count == 1)  // and they all agree on the single bound port
    }

    // MARK: - SSE keepalive for long-running tool calls

    /// A gated `tools/call` can block for minutes (a `nucleic_worker` spawn awaiting a whole
    /// worker session, a human answering `approve`). For an SSE-capable client the server must NOT
    /// go byte-silent that whole time — the spawned CLI's HTTP client aborts a response that stalls
    /// past its ~300s headers/body timeout, which is what made `nucleic_worker` "disconnect
    /// mid-session." Instead it flushes the head at once, streams `: keepalive` comments while the
    /// handler runs, then delivers the JSON-RPC result as a terminal `data:` event.
    @Test func streamingToolCallEmitsKeepalivesThenResult() async throws {
        let socket = "/tmp/nuc-sse-\(UUID().uuidString.prefix(8)).sock"
        // Short cadence so many keepalives land inside the test window.
        let server = MCPApprovalServer(sseKeepaliveInterval: .milliseconds(40))
        _ = try await server.start(unixSocketPath: socket)
        defer { Task { await server.stop() } }

        let started = HandlerProbe()
        let release = HandlerProbe()
        await server.registerOrchestraWorker(token: "orch") { _ in
            await started.trip()
            _ = await release.tripped(withinMs: 5000)  // park until the test releases us
            return .spawned(workerID: SessionID(rawValue: "worker-1"), title: "scan", model: "m")
        }

        let request: JSONValue = [
            "jsonrpc": "2.0", "id": 7, "method": "tools/call",
            "params": [
                "name": "nucleic_worker", "arguments": ["task": "scan", "prompt": "check it"],
            ],
        ]
        let bodyData = try request.encodedData()
        var head = "POST /mcp HTTP/1.1\r\nHost: nucleic\r\nContent-Type: application/json\r\n"
        head += "Accept: text/event-stream\r\nAuthorization: Bearer orch\r\n"
        head += "Content-Length: \(bodyData.count)\r\n\r\n"

        let fd = unixConnect(socketPath: socket)
        #expect(fd >= 0)
        defer { close(fd) }
        (Data(head.utf8) + bodyData).withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var off = 0
            while off < raw.count {
                let n = write(fd, base + off, raw.count - off)
                if n > 0 { off += n } else { break }
            }
        }
        #expect(await started.tripped())

        // While the handler is parked: the head is flushed immediately and keepalives stream — but
        // no result yet.
        let opening = await readAvailable(fd: fd, forMs: 300)
        #expect(opening.contains("HTTP/1.1 200"))
        #expect(opening.lowercased().contains("content-type: text/event-stream"))
        #expect(opening.contains(": keepalive"))
        #expect(!opening.contains("data: "))

        // Release the handler: the JSON-RPC result arrives as the terminal `data:` event (matching id).
        await release.trip()
        let tail = await readAvailable(fd: fd, forMs: 2000)
        #expect(tail.contains("data: "))
        #expect(tail.contains(#""id":7"#))
        // The spawn ack JSON rides as an MCP text block, so its quotes are backslash-escaped on the
        // wire: `\"worker_id\":\"worker-1\"`.
        #expect(tail.contains(#"\"worker_id\":\"worker-1\""#))
    }

    /// A client that does NOT accept `text/event-stream` keeps the buffered single-response path:
    /// a plain `application/json` body with `Content-Length`, no SSE framing. (URLSession sends
    /// `Accept: */*`, so `post(...)` already exercises this — assert the shape explicitly here.)
    @Test func nonSSEClientKeepsBufferedResponse() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }
        await server.register(token: "t") { _ in .deny(message: "n/a") }

        let response = try await post(
            [
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": [
                    "name": "approve",
                    "arguments": ["tool_name": "Read", "input": [:]],
                ],
            ], port: port, token: "t")
        #expect(response.status == 200)
        #expect(response.body?["result"]?["content"]?[0]?["text"]?.stringValue != nil)
    }

    /// Read whatever the server streams on `fd` for up to `forMs`, off the test task so the blocking
    /// reads never stall it. A short `SO_RCVTIMEO` lets the loop poll to its deadline and stop early
    /// on EOF once the server closes the stream.
    private func readAvailable(fd: Int32, forMs: Int) async -> String {
        await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                var tv = timeval(tv_sec: 0, tv_usec: 100_000)  // 100ms poll granularity
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                var out = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                var elapsed = 0
                while elapsed < forMs {
                    let n = read(fd, &buf, buf.count)
                    if n > 0 { out.append(contentsOf: buf[0..<n]) }
                    else if n == 0 { break }  // EOF — server closed the stream after the result
                    elapsed += 100
                }
                cont.resume(returning: String(decoding: out, as: UTF8.self))
            }
        }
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

    /// The in-flight half of a command (docs/HYDRASHELL.md §5.1): announced while it runs, joined to its
    /// completion by the gate token both events carry.
    @Test func decodesExecStartEvent() throws {
        let calls = MCPApprovalServer.parseShellBatch(
            batch([
                .object([
                    "kind": .string("exec-start"), "seq": .number(1), "ts": .number(1),
                    "token": .number(9), "elapsedMs": .number(413),
                    "argv": .array([.string("make"), .string("-j8")]),
                    "cwd": .string("/workspace"),
                    "pipeline": .object(["id": .number(2), "index": .number(0), "len": .number(2)]),
                ]),
                .object([
                    "kind": .string("exec"), "token": .number(9),
                    "argv": .array([.string("make"), .string("-j8")]),
                    "cwd": .string("/workspace"), "exitCode": .number(0),
                    "durationMs": .number(61_000),
                ]),
                // No argv is nothing a running row could name, and the completion reports it anyway.
                .object(["kind": .string("exec-start"), "token": .number(10), "cwd": .string("/")]),
                // An elapsed time that would back-date the row into the distant past is clamped;
                // it stamps a row the panel counts up from.
                .object([
                    "kind": .string("exec-start"), "token": .number(11),
                    "elapsedMs": .number(-5_000_000_000), "argv": .array([.string("ls")]),
                    "cwd": .string("/"),
                ]),
            ]))
        #expect(calls.count == 3)
        #expect(
            calls[0].kind
                == .execStart(
                    argv: ["make", "-j8"], cwd: "/workspace", elapsedMs: 413,
                    pipeline: HydrashellPipelineSlot(id: 2, index: 0, length: 2)))
        #expect(calls[2].kind == .execStart(argv: ["ls"], cwd: "/", elapsedMs: 0, pipeline: nil))
        // The join: same shell, same token, so the row that was spinning becomes the finished one.
        #expect(calls[0].execToken == 9)
        #expect(calls[1].execToken == 9)
        #expect(calls[0].shellID == calls[1].shellID)
    }

    /// A shell killed mid-command (docs/HYDRASHELL.md §5.7): the commands that never returned become
    /// finished execs exiting with the signal (and keep their token, so an in-flight row retires),
    /// and the kill itself is a `terminated` row rather than a silence.
    @Test func decodesKilledShellEvents() throws {
        let calls = MCPApprovalServer.parseShellBatch(
            batch([
                .object([
                    "kind": .string("exec-unfinished"), "token": .number(4),
                    "argv": .array([.string("pkill"), .string("-f"), .string("marker")]),
                    "cwd": .string("/w"), "exitCode": .number(143), "durationMs": .number(7),
                ]),
                .object([
                    "kind": .string("terminated"), "signal": .string("SIGTERM"),
                    "unfinished": .number(1),
                ]),
                .object([
                    "kind": .string("terminated"), "recovered": .bool(true), "unfinished": .number(0),
                ]),
                // No argv: nothing to name, so nothing to render.
                .object(["kind": .string("exec-unfinished"), "token": .number(5)]),
            ]))
        #expect(calls.count == 3)
        #expect(
            calls[0].kind
                == .exec(
                    argv: ["pkill", "-f", "marker"], cwd: "/w", exitCode: 143, durationMs: 7,
                    pipeline: nil))
        #expect(calls[0].execToken == 4)
        guard case .policy(let lever, let value, let action, let note) = calls[1].kind else {
            Issue.record("terminated should decode as a policy row")
            return
        }
        #expect(lever == "signal")
        #expect(value == "SIGTERM")
        #expect(action == "terminated")
        #expect(note.contains("1 command(s) never returned"))
        guard case .policy(_, let recoveredValue, _, let recoveredNote) = calls[2].kind else {
            Issue.record("a recovered kill should decode as a policy row")
            return
        }
        #expect(recoveredValue == "SIGKILL")
        #expect(recoveredNote.contains("journal"))
    }

    /// A stage of `a | b | c` carries the slot that joins its exec event to the pipeline's `pipe`
    /// events, and the batch's `shellId` scopes the per-process pipeline counter.
    @Test func decodesExecPipelineSlotAndShellID() throws {
        let calls = MCPApprovalServer.parseShellBatch(
            batch([
                .object([
                    "kind": .string("exec"), "argv": .array([.string("sh")]),
                    "cwd": .string("/workspace"), "exitCode": .number(0),
                    "pipeline": .object([
                        "id": .number(4), "index": .number(1), "len": .number(2),
                    ]),
                ])
            ]))
        #expect(calls.count == 1)
        #expect(calls[0].shellID == "ab-12")
        #expect(
            calls[0].kind
                == .exec(
                    argv: ["sh"], cwd: "/workspace", exitCode: 0, durationMs: nil,
                    pipeline: HydrashellPipelineSlot(id: 4, index: 1, length: 2)))
    }

    /// A malformed or absent slot means "not in a pipeline" — the case for almost every command —
    /// and must never cost the whole exec event.
    ///
    /// These numbers bound loops and get `+ 1`'d in the viewer, so nonsense is dropped here rather
    /// than trusted downstream: a negative `len` reached a SwiftUI `Range` and trapped the app.
    @Test func execSurvivesAMalformedPipelineSlot() throws {
        func slot(_ fields: [String: JSONValue]) -> MCPApprovalServer.ShellReportCall.Kind? {
            MCPApprovalServer.parseShellBatch(
                batch([
                    .object([
                        "kind": .string("exec"), "argv": .array([.string("ls")]),
                        "cwd": .string("/"), "exitCode": .number(0),
                        "pipeline": .object(fields),
                    ])
                ])
            ).first?.kind
        }
        let unattributed = MCPApprovalServer.ShellReportCall.Kind.exec(
            argv: ["ls"], cwd: "/", exitCode: 0, durationMs: nil, pipeline: nil)

        #expect(slot(["id": .number(4)]) == unattributed)  // no index/len
        #expect(slot(["id": .number(4), "index": .number(0), "len": .number(-1)]) == unattributed)
        #expect(slot(["id": .number(4), "index": .number(-1), "len": .number(2)]) == unattributed)
        // A stage must fall inside its own pipeline, and no pipeline is 100k stages long.
        #expect(slot(["id": .number(4), "index": .number(5), "len": .number(2)]) == unattributed)
        #expect(slot(["id": .number(4), "index": .number(0), "len": .number(100_000)]) == unattributed)
    }

    /// Pipe link indices size the viewer's stage list, so they are clamped rather than trusted.
    @Test func clampsPipeStageIndices() throws {
        let calls = MCPApprovalServer.parseShellBatch(
            batch([
                .object([
                    "kind": .string("pipe"), "pipelineId": .number(1),
                    "fromIndex": .number(-3), "toIndex": .number(5_000_000),
                    "bytes": .number(0), "previewB64": .string(""),
                ])
            ]))
        #expect(
            calls.first?.kind
                == .pipe(
                    pipelineID: 1, fromIndex: 0, toIndex: MCPApprovalServer.maxPipelineStages,
                    fromText: "", toText: "", bytes: 0, truncated: false, hash: "",
                    previewB64: ""))
    }

    @Test func acceptsLegacyBatchWithoutEmitterAttribution() {
        let calls = MCPApprovalServer.parseShellBatch(.object([
            "type": .string("shell-batch"),
            "events": .array([.object([
                "kind": .string("dropped"), "count": .number(1),
            ])]),
        ]))
        #expect(calls.count == 1)
        #expect(calls[0].environment == nil)
    }

    @Test func decodesStateAndCompatEvents() throws {
        let calls = MCPApprovalServer.parseShellBatch(
            batch([
                .object([
                    "kind": .string("cd"), "seq": .number(1), "ts": .number(1),
                    "from": .string("/workspace"), "to": .string("/tmp"),
                ]),
                .object([
                    "kind": .string("export"), "seq": .number(2), "ts": .number(2),
                    "op": .string("export"), "names": .array([.string("FOO"), .string("BAR")]),
                ]),
                .object([
                    "kind": .string("fallback"), "seq": .number(3), "ts": .number(3),
                    "reason": .string("parse-error: x"), "input": .string("if then fi"),
                ]),
                .object([
                    "kind": .string("dropped"), "seq": .number(4), "ts": .number(4),
                    "count": .number(7),
                ]),
            ]))
        #expect(calls.count == 4)
        #expect(calls[0].kind == .cd(from: "/workspace", to: "/tmp"))
        #expect(calls[1].kind == .export(op: "export", names: ["FOO", "BAR"]))
        #expect(calls[2].kind == .fallback(reason: "parse-error: x", input: "if then fi"))
        #expect(calls[3].kind == .dropped(count: 7))
    }

    /// `policy` events (docs/HYDRASHELL.md §4.3) are how a bypass attempt reaches the feed: an agent
    /// that sets hydrashell's old kill switch in its own environment gets an `ignored` row instead of a
    /// shell that quietly stopped reporting. The `honored` twin records the operator break-glass.
    @Test func decodesPolicyEvents() throws {
        let calls = MCPApprovalServer.parseShellBatch(
            batch([
                .object([
                    "kind": .string("policy"), "seq": .number(1), "ts": .number(1),
                    "lever": .string("NUCLEIC_HYDRASHELL_DISABLE"), "value": .string("1"),
                    "action": .string("ignored"), "note": .string("read only from the policy file"),
                ]),
                .object([
                    "kind": .string("policy"), "seq": .number(2), "ts": .number(2),
                    "lever": .string("disable"), "value": .string("1"),
                    "action": .string("honored"), "note": .string("operator break-glass"),
                ]),
                // A lever with no name renders nothing a viewer could act on.
                .object([
                    "kind": .string("policy"), "seq": .number(3), "ts": .number(3),
                    "value": .string("1"),
                ]),
            ]))
        #expect(calls.count == 2)
        #expect(
            calls[0].kind
                == .policy(
                    lever: "NUCLEIC_HYDRASHELL_DISABLE", value: "1", action: "ignored",
                    note: "read only from the policy file"))
        #expect(
            calls[1].kind
                == .policy(
                    lever: "disable", value: "1", action: "honored", note: "operator break-glass"))
    }

    @Test func decodesDataFlowEvents() throws {
        let calls = MCPApprovalServer.parseShellBatch(
            batch([
                .object([
                    "kind": .string("redirect"), "seq": .number(1), "ts": .number(1),
                    "cmdSeq": .number(0), "op": .string(">>"), "fd": .number(1),
                    "target": .string("/workspace/out.log"), "bytes": .number(1832),
                    "truncated": .bool(false), "hash": .string("deadbeef"),
                    "previewB64": .string("aGk="),
                ]),
                .object([
                    "kind": .string("redirect"), "seq": .number(2), "ts": .number(2),
                    "op": .string(">"), "fd": .number(1), "target": .string("/dev/null"),
                    "bytes": .number(0), "truncated": .bool(false), "hash": .string(""),
                    "previewB64": .string(""),
                ]),
                .object([
                    "kind": .string("cmdsub"), "seq": .number(3), "ts": .number(3),
                    "bytes": .number(90210), "truncated": .bool(true),
                    "hash": .string("c0ffee"), "previewB64": .string("eA=="),
                ]),
            ]))
        #expect(calls.count == 3)
        #expect(
            calls[0].kind
                == .redirect(
                    op: ">>", fd: 1, target: "/workspace/out.log", bytes: 1832, truncated: false,
                    hash: "deadbeef", previewB64: "aGk="))
        // Special-file redirect: metadata only, empty preview.
        #expect(
            calls[1].kind
                == .redirect(
                    op: ">", fd: 1, target: "/dev/null", bytes: 0, truncated: false, hash: "",
                    previewB64: ""))
        #expect(
            calls[2].kind == .cmdsub(bytes: 90210, truncated: true, hash: "c0ffee", previewB64: "eA=="))
    }

    @Test func decodesPipeEvents() throws {
        let calls = MCPApprovalServer.parseShellBatch(
            batch([
                .object([
                    "kind": .string("pipe"), "seq": .number(1), "ts": .number(1),
                    "pipelineId": .number(7), "fromIndex": .number(0), "toIndex": .number(1),
                    "bytes": .number(6), "truncated": .bool(false), "hash": .string("abc123"),
                    "previewB64": .string("YQpiCmMK"),
                ])
            ]))
        #expect(calls.count == 1)
        #expect(
            calls[0].kind
                == .pipe(
                    pipelineID: 7, fromIndex: 0, toIndex: 1, fromText: "", toText: "",
                    bytes: 6, truncated: false, hash: "abc123", previewB64: "YQpiCmMK"))
    }

    /// A link carries the commands either side of it, rendered from their AST at spawn — the only
    /// way to name a compound stage, since its exec events can't say which one owned the pipe.
    @Test func decodesPipeStageText() throws {
        let calls = MCPApprovalServer.parseShellBatch(
            batch([
                .object([
                    "kind": .string("pipe"), "pipelineId": .number(1),
                    "fromIndex": .number(0), "toIndex": .number(1),
                    "fromText": .string("{ echo one; echo two }"), "toText": .string("cat"),
                    "bytes": .number(8), "previewB64": .string(""),
                ])
            ]))
        #expect(
            calls.first?.kind
                == .pipe(
                    pipelineID: 1, fromIndex: 0, toIndex: 1, fromText: "{ echo one; echo two }",
                    toText: "cat", bytes: 8, truncated: false, hash: "", previewB64: ""))
    }

    @Test func skipsUnknownKindsAndRejectsNonBatch() throws {
        let mixed = MCPApprovalServer.parseShellBatch(
            batch([
                .object(["kind": .string("mystery")]),
                .object([
                    "kind": .string("exec"), "argv": .array([.string("true")]),
                    "cwd": .string("/"), "exitCode": .number(0),
                ]),
            ]))
        #expect(mixed.count == 1)
        #expect(
            mixed[0].kind
                == .exec(argv: ["true"], cwd: "/", exitCode: 0, durationMs: nil, pipeline: nil))

        let notBatch = MCPApprovalServer.parseShellBatch(
            .object(["type": .string("command-batch"), "events": .array([])]))
        #expect(notBatch.isEmpty)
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

    @Test func drainHandlesEmptyAndGarbage() {
        #expect(MacVMAgentWire.ShellEvents.decodeBatches(base64: "").isEmpty)
        #expect(MacVMAgentWire.ShellEvents.decodeBatches(base64: "not valid base64!!!").isEmpty)
    }
}

/// The four `nucleic_knowledge_*` tools: one registration gates all of them, the wire shapes come
/// straight from ``KnowledgeTypes``, and the argument parsers are exercised on their own so a
/// snake_case slip or a lenient-drop regression fails here rather than in an agent's tool call.
@Suite struct MCPKnowledgeToolTests {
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

    private static let toolNames = [
        "nucleic_knowledge_search", "nucleic_knowledge_get",
        "nucleic_knowledge_add", "nucleic_knowledge_edit",
    ]

    /// Records the request each closure saw, so the routing assertions can prove the *call* reached
    /// the right closure rather than merely that some JSON came back.
    private actor Seen {
        var search: KnowledgeSearchRequest?
        var get: KnowledgeGetRequest?
        var add: KnowledgeAddRequest?
        var edit: KnowledgeEditRequest?
        func record(_ v: KnowledgeSearchRequest) { search = v }
        func record(_ v: KnowledgeGetRequest) { get = v }
        func record(_ v: KnowledgeAddRequest) { add = v }
        func record(_ v: KnowledgeEditRequest) { edit = v }
    }

    private func stubHandlers(seen: Seen) -> KnowledgeToolHandlers {
        KnowledgeToolHandlers(
            search: { request in
                await seen.record(request)
                return .result(KnowledgeSearchResult(matches: [], totalEntityCount: 12))
            },
            get: { request in
                await seen.record(request)
                return .result(
                    KnowledgeGetResult(entries: [
                        .notFound(name: "MergeQeue", suggestions: ["MergeQueue"])
                    ]))
            },
            add: { request in
                await seen.record(request)
                return .result(
                    KnowledgeAddResult(
                        createdEntities: ["MergeQueue"], autoCreatedEntities: ["WorktreeMerge"],
                        addedObservations: 2, skippedDuplicateObservations: 1, addedRelations: 1,
                        addedAnchors: 1))
            },
            edit: { request in
                await seen.record(request)
                return .result(
                    KnowledgeEditResult(outcomes: [.applied(description: "renamed A -> B")]))
            })
    }

    @Test func advertisesAndServesKnowledgeToolsOnlyWhenRegistered() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        // (a) A token with no knowledge registration: none of the four are advertised, and a direct
        // call to each comes back as the contract's `denied` envelope rather than an RPC error.
        await server.register(token: "plain") { _ in .deny(message: "n/a") }
        let plainList = try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"], port: port, token: "plain")
        let plainNames = (plainList.body?["result"]?["tools"]?.arrayValue ?? [])
            .compactMap { $0["name"]?.stringValue }
        for name in Self.toolNames { #expect(!plainNames.contains(name)) }

        let denied = #"{"denied":true,"message":"Project knowledge tools are not enabled in this session."}"#
        for (index, name) in Self.toolNames.enumerated() {
            let refused = try await post(
                [
                    "jsonrpc": "2.0", "id": .number(Double(10 + index)), "method": "tools/call",
                    "params": ["name": .string(name), "arguments": ["names": ["X"]]],
                ], port: port, token: "plain")
            #expect(refused.body?["result"]?["content"]?[0]?["text"]?.stringValue == denied)
        }

        // (b) After registerKnowledge all four are advertised, search/get carry readOnlyHint, and
        // calls route to the matching closure.
        let seen = Seen()
        await server.register(token: "kg") { _ in .deny(message: "n/a") }
        await server.registerKnowledge(token: "kg", handlers: stubHandlers(seen: seen))

        let list = try await post(
            ["jsonrpc": "2.0", "id": 2, "method": "tools/list"], port: port, token: "kg")
        let tools = list.body?["result"]?["tools"]?.arrayValue ?? []
        let names = tools.compactMap { $0["name"]?.stringValue }
        for name in Self.toolNames { #expect(names.contains(name)) }

        func tool(_ name: String) -> JSONValue? { tools.first { $0["name"]?.stringValue == name } }
        // Reading the graph is read-only, so the CLI may run it beside sibling calls; writing is not.
        #expect(tool("nucleic_knowledge_search")?["annotations"]?["readOnlyHint"]?.boolValue == true)
        #expect(tool("nucleic_knowledge_get")?["annotations"]?["readOnlyHint"]?.boolValue == true)
        #expect(tool("nucleic_knowledge_add")?["annotations"] == nil)
        #expect(tool("nucleic_knowledge_edit")?["annotations"] == nil)
        // The doctrine that makes the graph worth having must survive into the advertised text.
        let searchDescription = tool("nucleic_knowledge_search")?["description"]?.stringValue ?? ""
        #expect(searchDescription.contains("QUERY THIS FIRST"))
        #expect(searchDescription.contains("nucleic_knowledge_add"))
        let addDescription = tool("nucleic_knowledge_add")?["description"]?.stringValue ?? ""
        #expect(addDescription.contains("unlinked_entities"))
        #expect(addDescription.contains("THIS SAME CALL"))
        #expect(addDescription.contains("`feature` entity"))
        #expect(addDescription.contains("current progress"))
        #expect(addDescription.contains("Feature progress is explicitly in scope"))
        // Stepped rather than one chain: JSONValue has both a String and an Int subscript, so an
        // eight-deep chain is 2^8 overload combinations and the type checker gives up on it.
        let addSchema: JSONValue? = tool("nucleic_knowledge_add")?["inputSchema"]
        let entitySchema: JSONValue? = addSchema?["properties"]?["entities"]?["items"]
        let typeSchema: JSONValue? = entitySchema?["properties"]?["type"]
        let typeDescription = typeSchema?["description"]?.stringValue ?? ""
        #expect(typeDescription.contains("\"feature\""))
        #expect(typeDescription.contains("implementation-progress"))
        let editDescription = tool("nucleic_knowledge_edit")?["description"]?.stringValue ?? ""
        #expect(editDescription.contains("degree-zero"))
        #expect(editDescription.contains("`feature` plan and progress"))
        #expect(tool("nucleic_knowledge_get")?["inputSchema"]?["required"] == .array([.string("names")]))

        // search: snake_case arguments land on the request, and the reply is the contract's wire shape.
        let search = try await post(
            [
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": [
                    "name": "nucleic_knowledge_search",
                    "arguments": [
                        "query": "merge queue", "entity_type": "component",
                        "path": "Sources/NucleicCore", "limit": 5,
                    ],
                ],
            ], port: port, token: "kg")
        #expect(search.status == 200)
        let seenSearch = await seen.search
        #expect(
            seenSearch
                == KnowledgeSearchRequest(
                    query: "merge queue", entityType: "component", path: "Sources/NucleicCore",
                    limit: 5))
        #expect(
            search.body?["result"]?["content"]?[0]?["text"]?.stringValue
                == #"{"match_count":0,"matches":[],"ok":true,"total_entity_count":12}"#)

        // get: the pinned end-to-end wire string, including the not-found + suggestions shape.
        let get = try await post(
            [
                "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                "params": [
                    "name": "nucleic_knowledge_get",
                    "arguments": ["names": ["MergeQeue", "  "]],
                ],
            ], port: port, token: "kg")
        let seenGet = await seen.get
        #expect(seenGet == KnowledgeGetRequest(names: ["MergeQeue"]))
        #expect(
            get.body?["result"]?["content"]?[0]?["text"]?.stringValue
                == #"{"entities":[{"found":false,"name":"MergeQeue","suggestions":["MergeQueue"]}],"ok":true}"#)

        // add: entities + relations thread through, and the counts round-trip on the wire.
        let add = try await post(
            [
                "jsonrpc": "2.0", "id": 5, "method": "tools/call",
                "params": [
                    "name": "nucleic_knowledge_add",
                    "arguments": [
                        "entities": [
                            [
                                "name": "MergeQueue", "type": "component",
                                "observations": ["Serializes worktree merges."],
                                "anchors": [["path": "Sources/NucleicCore/MergeQueue.swift"]],
                            ]
                        ],
                        "relations": [
                            ["from": "MergeQueue", "to": "WorktreeMerge", "type": "serializes"]
                        ],
                    ],
                ],
            ], port: port, token: "kg")
        let seenAdd = await seen.add
        #expect(seenAdd?.entities.first?.name == "MergeQueue")
        #expect(seenAdd?.relations == [
            KnowledgeRelationUpsert(from: "MergeQueue", to: "WorktreeMerge", type: "serializes")
        ])
        #expect(
            add.body?["result"]?["content"]?[0]?["text"]?.stringValue
                == #"{"added_anchors":1,"added_observations":2,"added_relations":1,"auto_created_entities":["WorktreeMerge"],"created_entities":["MergeQueue"],"existing_entities":[],"ok":true,"skipped_duplicate_observations":1,"skipped_duplicate_relations":0,"unlinked_entities":[],"unlinked_entity_count":0}"#)

        // edit: a readable operation reaches the closure and the per-operation outcome comes back.
        let edit = try await post(
            [
                "jsonrpc": "2.0", "id": 6, "method": "tools/call",
                "params": [
                    "name": "nucleic_knowledge_edit",
                    "arguments": [
                        "operations": [["op": "rename_entity", "name": "A", "new_name": "B"]]
                    ],
                ],
            ], port: port, token: "kg")
        let seenEdit = await seen.edit
        #expect(seenEdit
            == KnowledgeEditRequest(operations: [.renameEntity(name: "A", newName: "B")]))
        #expect(
            edit.body?["result"]?["content"]?[0]?["text"]?.stringValue
                == #"{"applied_count":1,"failed_count":0,"ok":true,"operations":[{"description":"renamed A -> B","ok":true}],"unlinked_entities":[],"unlinked_entity_count":0}"#)
    }

    /// A batch whose operations are ALL unreadable must never reach the store as an empty request —
    /// `{"ok":true,"applied_count":0}` would read to the agent as "nothing needed doing".
    @Test func knowledgeEditDeniesABatchWithNoReadableOperations() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        let seen = Seen()
        await server.register(token: "kg") { _ in .deny(message: "n/a") }
        await server.registerKnowledge(token: "kg", handlers: stubHandlers(seen: seen))

        let call = try await post(
            [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": [
                    "name": "nucleic_knowledge_edit",
                    "arguments": [
                        "operations": [
                            ["op": "teleport_entity", "name": "A"],
                            ["op": "rename_entity", "name": "A"],
                        ]
                    ],
                ],
            ], port: port, token: "kg")
        #expect(
            call.body?["result"]?["content"]?[0]?["text"]?.stringValue
                == #"{"denied":true,"message":"No usable operations: every entry was missing `op`, named an unknown `op`, or omitted a field that op requires."}"#)
        let neverAsked = await seen.edit
        #expect(neverAsked == nil)  // the store was never asked

        // No `operations` key at all — a single op flattened to the top level. That is a different
        // mistake from unusable entries, and saying "every entry was missing `op`" would invite the
        // same retry, so it gets the shape message instead.
        let flattened = try await post(
            [
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": [
                    "name": "nucleic_knowledge_edit",
                    "arguments": ["op": "delete_entity", "name": "Stale"],
                ],
            ], port: port, token: "kg")
        #expect(
            flattened.body?["result"]?["content"]?[0]?["text"]?.stringValue
                == #"{"denied":true,"message":"`operations` must be a non-empty array of edit operations — wrap each op object in the `operations` array."}"#
        )
        // An empty array has no entries to have been unusable, so it reads the same way.
        let empty = try await post(
            [
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": [
                    "name": "nucleic_knowledge_edit",
                    "arguments": ["operations": []],
                ],
            ], port: port, token: "kg")
        #expect(
            empty.body?["result"]?["content"]?[0]?["text"]?.stringValue
                == #"{"denied":true,"message":"`operations` must be a non-empty array of edit operations — wrap each op object in the `operations` array."}"#
        )
        let stillNeverAsked = await seen.edit
        #expect(stillNeverAsked == nil)
    }

    /// Unregistering a token takes the graph with it, so a settled run's tools stop being advertised.
    @Test func unregisterRemovesTheKnowledgeRegistration() async throws {
        let server = MCPApprovalServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        await server.registerKnowledge(token: "kg", handlers: stubHandlers(seen: Seen()))
        // The graph alone authenticates the token — no other tool is registered.
        let list = try await post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"], port: port, token: "kg")
        #expect((list.body?["result"]?["tools"]?.arrayValue ?? []).count == 4)

        await server.unregister(token: "kg")
        let after = try await post(
            ["jsonrpc": "2.0", "id": 2, "method": "tools/list"], port: port, token: "kg")
        #expect(after.status == 401)
    }

    // MARK: - Parsers

    @Test func parsesKnowledgeSearchArgumentsAndDelegatesClamping() {
        let full = MCPApprovalServer.parseKnowledgeSearchRequest(
            [
                "query": "  merge queue  ", "entity_type": " component ",
                "path": " Sources/App ", "limit": 7,
            ])
        #expect(full.query == "merge queue")
        #expect(full.entityType == "component")
        #expect(full.path == "Sources/App")
        #expect(full.limit == 7)
        #expect(full.isOverview == false)

        // Absent everything is overview mode at the contract's default page size.
        let bare = MCPApprovalServer.parseKnowledgeSearchRequest(nil)
        #expect(bare.query == nil)
        #expect(bare.isOverview)
        #expect(bare.limit == KnowledgeSearchRequest.defaultLimit)

        // A blank query is overview mode too, not a search for the empty string.
        #expect(MCPApprovalServer.parseKnowledgeSearchRequest(["query": "   "]).isOverview)

        // Clamping is the request type's job; the parser just hands the raw value over.
        #expect(MCPApprovalServer.parseKnowledgeSearchRequest(["limit": 5000]).limit
            == KnowledgeSearchRequest.maxLimit)
        #expect(MCPApprovalServer.parseKnowledgeSearchRequest(["limit": 0]).limit == 1)
        // A non-integer limit falls back to the default rather than to zero.
        #expect(MCPApprovalServer.parseKnowledgeSearchRequest(["limit": "lots"]).limit
            == KnowledgeSearchRequest.defaultLimit)
    }

    @Test func parsesKnowledgeGetNamesAndDropsBlanks() {
        #expect(
            MCPApprovalServer.parseKnowledgeGetRequest(
                ["names": [" MergeQueue ", "", "   ", "WorktreeMerge", 7]]
            ).names == ["MergeQueue", "WorktreeMerge"])
        #expect(MCPApprovalServer.parseKnowledgeGetRequest(nil).names.isEmpty)
    }

    @Test func parsesKnowledgeAddAndDropsMalformedEntries() {
        let request = MCPApprovalServer.parseKnowledgeAddRequest([
            "entities": [
                [
                    "name": " MergeQueue ", "type": " component ",
                    "observations": [" Serializes worktree merges. ", "   "],
                    "anchors": [
                        ["path": " Sources/NucleicCore/MergeQueue.swift ", "detail": " enqueue() "],
                        ["detail": "no path, dropped"],
                    ],
                ],
                ["type": "component"],  // no name — dropped
                ["name": "  "],  // blank name — dropped
                ["name": "Bare"],  // no type/observations/anchors is fine
            ],
            "relations": [
                ["from": " MergeQueue ", "to": " WorktreeMerge ", "type": " serializes "],
                ["from": "MergeQueue", "type": "serializes"],  // missing `to` — dropped
                ["from": "MergeQueue", "to": "WorktreeMerge"],  // missing `type` — dropped
            ],
        ])
        #expect(request.entities.count == 2)
        let first = request.entities[0]
        #expect(first.name == "MergeQueue")
        #expect(first.type == "component")
        #expect(first.observations == ["Serializes worktree merges."])
        #expect(first.anchors == [
            KnowledgeAnchorUpsert(path: "Sources/NucleicCore/MergeQueue.swift", detail: "enqueue()")
        ])
        #expect(request.entities[1] == KnowledgeEntityUpsert(name: "Bare"))
        #expect(request.relations == [
            KnowledgeRelationUpsert(from: "MergeQueue", to: "WorktreeMerge", type: "serializes")
        ])

        let empty = MCPApprovalServer.parseKnowledgeAddRequest(nil)
        #expect(empty.entities.isEmpty)
        #expect(empty.relations.isEmpty)
    }

    @Test func parsesEveryKnowledgeEditOperationVariant() {
        let request = MCPApprovalServer.parseKnowledgeEditRequest([
            "operations": [
                ["op": "rename_entity", "name": " MergeQueue ", "new_name": " MergeCoordinator "],
                ["op": "set_entity_type", "name": "MergeQueue", "type": "component"],
                ["op": "merge_entities", "source": " Merge queue ", "into": " MergeQueue "],
                ["op": "delete_entity", "name": "Stale"],
                ["op": "update_observation", "id": 7, "text": " Now true. "],
                ["op": "delete_observation", "id": 9],
                ["op": "delete_relation", "from": "A", "to": "B", "type": "depends_on"],
                ["op": "add_anchor", "entity": "MergeQueue", "path": "Sources/A.swift",
                 "detail": "enqueue()"],
                ["op": "add_anchor", "entity": "MergeQueue", "path": "Sources/B.swift"],
                ["op": "remove_anchor", "entity": "MergeQueue", "path": "Sources/C.swift"],
            ]
        ])
        #expect(request.operations == [
            .renameEntity(name: "MergeQueue", newName: "MergeCoordinator"),
            .setEntityType(name: "MergeQueue", type: "component"),
            .mergeEntities(source: "Merge queue", into: "MergeQueue"),
            .deleteEntity(name: "Stale"),
            .updateObservation(id: 7, text: "Now true."),
            .deleteObservation(id: 9),
            .deleteRelation(from: "A", to: "B", type: "depends_on"),
            .addAnchor(entity: "MergeQueue", path: "Sources/A.swift", detail: "enqueue()"),
            .addAnchor(entity: "MergeQueue", path: "Sources/B.swift", detail: nil),
            .removeAnchor(entity: "MergeQueue", path: "Sources/C.swift"),
        ])
    }

    /// Lenient by design: one unreadable operation is dropped so its siblings still run. The
    /// wholly-unreadable batch is denied at the call site (see
    /// `knowledgeEditDeniesABatchWithNoReadableOperations`), not here.
    @Test func dropsUnreadableKnowledgeEditOperationsAndKeepsTheRest() {
        let request = MCPApprovalServer.parseKnowledgeEditRequest([
            "operations": [
                ["op": "teleport_entity", "name": "A"],  // unknown op
                ["name": "A", "new_name": "B"],  // no op at all
                ["op": "rename_entity", "name": "A"],  // missing new_name
                ["op": "update_observation", "text": "no id"],  // missing id
                ["op": "update_observation", "id": 3],  // missing text
                ["op": "delete_relation", "from": "A", "to": "B"],  // missing type
                ["op": "add_anchor", "entity": "A"],  // missing path
                ["op": "merge_entities", "source": "A"],  // missing into
                ["op": "delete_entity", "name": "Stale"],  // the one good one
            ]
        ])
        #expect(request.operations == [.deleteEntity(name: "Stale")])
        #expect(MCPApprovalServer.parseKnowledgeEditRequest(nil).operations.isEmpty)
    }
}
