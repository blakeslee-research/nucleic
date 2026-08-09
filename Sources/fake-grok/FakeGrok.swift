import Foundation
import NucleicCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Tier-2 contract-test stub. Its primary mode replays Grok's `-p` streaming-json contract;
/// it retains a secondary ACP mode for the generic ACP backend's protocol tests. ACP mode answers
/// the client's `initialize`/`session/new`/`session/load` handshake,
/// then on `session/prompt` plays a scripted turn: emits `session/update` notifications and issues
/// `session/request_permission` *requests*, asserting the client's reply matches the fixture's
/// expectation, before answering the prompt with a `stopReason`. Runs through the production
/// `ProcessHost` + `GrokBuildBackend` with no `grok` installed and no cost. The legacy ACP mode
/// remains available for generic ACP transport tests.
///
/// Fixture (FAKE_GROK_FIXTURE → one JSON object):
///   {
///     "sessionId": "grok-sess-1", "model": "grok-4",
///     "agentCapabilities": {"loadSession": true},   // optional; default {loadSession:true}
///     "authMethods": [],                            // optional; default [] (no auth round-trip)
///     "stopReason": "end_turn",                     // optional; default "end_turn"
///     "turn": [
///        {"notify": {"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hi"}}},
///        {"permission": {"toolCall": {...}, "expect": "allow"|"deny"|"cancel"}},
///        {"sleep": 30}
///     ]
///   }
///
/// Exit codes: 0 ok · 4 approval-reply mismatch · 5 setup/handshake failure.
@main
struct FakeGrok {
    static let peer = ACPPeer()

    static func main() async {
        if ProcessInfo.processInfo.environment["FAKE_GROK_HEADLESS"] == "1" {
            await runHeadlessFixture()
        }
        guard let fixturePath = ProcessInfo.processInfo.environment["FAKE_GROK_FIXTURE"] else {
            die(5, "FAKE_GROK_FIXTURE not set")
        }
        guard let data = FileManager.default.contents(atPath: fixturePath),
            let fixture = try? JSONValue(parsing: data), fixture.objectValue != nil
        else {
            die(5, "cannot read/parse fixture \(fixturePath)")
        }

        // Drive the JSON-RPC channel: read client messages on stdin, dispatch requests, resolve
        // the replies to our own outbound requests.
        do {
            for try await line in FileHandle.standardInput.bytes.lines {
                guard let msg = try? JSONValue(parsing: Data(line.utf8)) else { continue }
                let method = msg["method"]?.stringValue
                let id = msg["id"]
                if let method, let id, id != .null {
                    await handleRequest(method: method, id: id, params: msg["params"] ?? .object([:]),
                        fixture: fixture)
                } else if method == nil, let intID = msg["id"]?.intValue {
                    await peer.resolve(id: intID, result: msg["result"] ?? .null)
                }
                // method without id → a notification (e.g. session/cancel): ignored by the stub.
            }
        } catch {
            die(5, "stdin read failed: \(error)")
        }
        exit(0)  // client closed stdin (teardown) → clean exit
    }

    // MARK: - Headless `grok -p` fixture mode

    static func runHeadlessFixture() async -> Never {
        guard let fixturePath = ProcessInfo.processInfo.environment["FAKE_GROK_FIXTURE"],
            let fixture = try? String(contentsOfFile: fixturePath, encoding: .utf8)
        else { die(5, "cannot read headless fixture") }

        for rawLine in fixture.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine)
            guard let value = try? JSONValue(parsing: Data(line.utf8)),
                let directive = value["__fake__"]?.stringValue
            else {
                FileHandle.standardOutput.write(Data((line + "\n").utf8))
                continue
            }
            switch directive {
            case "sleep":
                try? await Task.sleep(for: .milliseconds(value["ms"]?.intValue ?? 10))
            case "approval":
                await performHeadlessApproval(value)
            case "mcp_tools_list":
                await performHeadlessMCPToolsList()
            default:
                die(5, "unknown headless directive \(directive)")
            }
        }
        exit(0)
    }

    static func performHeadlessApproval(_ directive: JSONValue) async {
        guard let configPath = ProcessInfo.processInfo.environment["NUCLEIC_GROK_HOOK_CONFIG"] else {
            die(5, "NUCLEIC_GROK_HOOK_CONFIG not set")
        }
        let scriptPath = URL(fileURLWithPath: configPath).deletingPathExtension()
            .appendingPathExtension("py").path
        guard let script = try? String(contentsOfFile: scriptPath, encoding: .utf8),
            let urlText = pythonLiteral(named: "URL", in: script),
            let authorization = pythonLiteral(named: "AUTHORIZATION", in: script),
            let url = URL(string: urlText)
        else { die(5, "could not discover headless hook bridge") }

        var body: [String: JSONValue] = [
            "tool_name": directive["tool_name"] ?? .string("unknown"),
            "tool_input": directive["input"] ?? .object([:]),
        ]
        if let id = directive["tool_call_id"] { body["tool_use_id"] = id }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONValue.object(body).encodedData()
        request.timeoutInterval = 60
        guard let (data, response) = try? await URLSession.shared.data(for: request),
            let http = response as? HTTPURLResponse, http.statusCode == 200,
            let reply = try? JSONValue(parsing: data),
            let decision = reply["decision"]?.stringValue
        else { die(4, "approval hook did not return a decision") }
        if let expected = directive["expect"]?.stringValue, decision != expected {
            die(4, "expected \(expected), got \(decision)")
        }
    }

    /// Discover Nucleic's MCP server the way the real `grok` does — from the project
    /// `.grok/config.toml` in the launch directory — call `tools/list`, and emit the tool names as
    /// an ordinary assistant text event so the test can assert on what the agent was actually
    /// offered. Exits non-zero if the config is missing or the server refuses the bearer, which is
    /// what turns "Grok was never given the tools" back into a failing test.
    static func performHeadlessMCPToolsList() async {
        let configPath = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".grok/config.toml")
        guard let toml = try? String(contentsOf: configPath, encoding: .utf8) else {
            die(5, "no .grok/config.toml in \(FileManager.default.currentDirectoryPath)")
        }
        guard let urlText = tomlString(key: "url", in: toml), let url = URL(string: urlText),
            let authorization = tomlString(key: "Authorization", in: toml)
        else { die(5, "no nucleic MCP server in .grok/config.toml") }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONValue.object([
            "jsonrpc": .string("2.0"), "id": .number(1), "method": .string("tools/list"),
            "params": .object([:]),
        ]).encodedData()
        request.timeoutInterval = 60
        guard let (data, response) = try? await URLSession.shared.data(for: request),
            let http = response as? HTTPURLResponse, http.statusCode == 200,
            let reply = try? JSONValue(parsing: data),
            let tools = reply["result"]?["tools"]?.arrayValue
        else { die(5, "tools/list failed at \(urlText)") }

        let names = tools.compactMap { $0["name"]?.stringValue }.sorted()
        write(.object([
            "type": .string("text"), "data": .string("tools: " + names.joined(separator: " ")),
        ]))
    }

    /// The value of the first `key = "…"` assignment in a TOML document. Enough for the two keys
    /// Nucleic writes; this stub does not need a TOML parser.
    static func tomlString(key: String, in toml: String) -> String? {
        for line in toml.split(separator: "\n") {
            let line = line.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix(key), line.dropFirst(key.count).hasPrefix(" = ") else { continue }
            return (try? JSONValue(parsing: Data(line.dropFirst(key.count + 3).utf8)))?.stringValue
        }
        return nil
    }

    static func pythonLiteral(named name: String, in script: String) -> String? {
        for line in script.split(separator: "\n") {
            let line = line.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("\(name) = ") else { continue }
            return (try? JSONValue(parsing: Data(line.dropFirst(name.count + 3).utf8)))?.stringValue
        }
        return nil
    }

    // MARK: - Request handling

    static func handleRequest(method: String, id: JSONValue, params: JSONValue, fixture: JSONValue) async {
        switch method {
        case "initialize":
            let caps = fixture["agentCapabilities"] ?? .object(["loadSession": .bool(true)])
            let authMethods = fixture["authMethods"] ?? .array([])
            reply(id: id, result: .object([
                "protocolVersion": .number(1),
                "agentCapabilities": caps,
                "authMethods": authMethods,
                "agentInfo": .object(["name": .string("fake-grok"), "version": .string("0.1")]),
            ]))
        case "authenticate":
            reply(id: id, result: .object([:]))
        case "session/new":
            let sid = fixture["sessionId"]?.stringValue ?? "grok-sess-fake"
            reply(id: id, result: .object(["sessionId": .string(sid)]))
        case "session/load":
            reply(id: id, result: .object([:]))
        case "session/prompt":
            // Play the turn concurrently so the read loop keeps draining (to receive our
            // request_permission replies).
            let sid = params["sessionId"]?.stringValue
                ?? fixture["sessionId"]?.stringValue ?? "grok-sess-fake"
            Task { await playTurn(promptID: id, sessionID: sid, fixture: fixture) }
        default:
            replyError(id: id, code: -32601, message: "unknown method \(method)")
        }
    }

    // MARK: - Turn playback

    static func playTurn(promptID: JSONValue, sessionID: String, fixture: JSONValue) async {
        for step in fixture["turn"]?.arrayValue ?? [] {
            if let update = step["notify"] {
                emitNotification(method: "session/update", params: .object([
                    "sessionId": .string(sessionID), "update": update,
                ]))
            } else if let permission = step["permission"] {
                await performPermission(permission, sessionID: sessionID)
            } else if let ms = step["sleep"]?.intValue {
                try? await Task.sleep(for: .milliseconds(ms))
            }
        }
        let stopReason = fixture["stopReason"]?.stringValue ?? "end_turn"
        reply(id: promptID, result: .object(["stopReason": .string(stopReason)]))
    }

    /// Issue an ACP `session/request_permission` request and assert the client's reply matches the
    /// fixture's `expect` (`allow`→an allow_* option selected, `deny`→a reject_* option selected,
    /// `cancel`→the cancelled outcome).
    static func performPermission(_ permission: JSONValue, sessionID: String) async {
        let toolCall = permission["toolCall"] ?? .object([:])
        let options = JSONValue.array([
            .object(["optionId": .string("allow-once"), "name": .string("Allow once"),
                "kind": .string("allow_once")]),
            .object(["optionId": .string("allow-always"), "name": .string("Always allow"),
                "kind": .string("allow_always")]),
            .object(["optionId": .string("reject-once"), "name": .string("Reject"),
                "kind": .string("reject_once")]),
        ])
        let id = await peer.nextOutboundID()
        emitRequest(id: id, method: "session/request_permission", params: .object([
            "sessionId": .string(sessionID), "toolCall": toolCall, "options": options,
        ]))
        let result = await peer.awaitReply(id: id)

        let outcome = result["outcome"] ?? .object([:])
        let kind = outcome["outcome"]?.stringValue
        let optionID = outcome["optionId"]?.stringValue ?? ""
        switch permission["expect"]?.stringValue {
        case "allow":
            guard kind == "selected", optionID.hasPrefix("allow") else {
                die(4, "expected an allow selection, got \(result.canonicalString())")
            }
        case "deny":
            guard kind == "selected", optionID.hasPrefix("reject") else {
                die(4, "expected a reject selection, got \(result.canonicalString())")
            }
        case "cancel":
            guard kind == "cancelled" else {
                die(4, "expected a cancelled outcome, got \(result.canonicalString())")
            }
        default:
            break  // no expectation — accept whatever the client decided
        }
    }

    // MARK: - Wire I/O

    static func reply(id: JSONValue, result: JSONValue) {
        write(.object(["jsonrpc": .string("2.0"), "id": id, "result": result]))
    }

    static func replyError(id: JSONValue, code: Int, message: String) {
        write(.object([
            "jsonrpc": .string("2.0"), "id": id,
            "error": .object(["code": .number(Double(code)), "message": .string(message)]),
        ]))
    }

    static func emitNotification(method: String, params: JSONValue) {
        write(.object(["jsonrpc": .string("2.0"), "method": .string(method), "params": params]))
    }

    static func emitRequest(id: Int, method: String, params: JSONValue) {
        write(.object([
            "jsonrpc": .string("2.0"), "id": .number(Double(id)),
            "method": .string(method), "params": params,
        ]))
    }

    private static let writeLock = NSLock()
    static func write(_ value: JSONValue) {
        guard let data = try? value.encodedData() else { return }
        writeLock.lock()
        defer { writeLock.unlock() }
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([0x0A]))
    }

    static func die(_ code: Int32, _ message: String) -> Never {
        FileHandle.standardError.write(Data(("fake-grok: " + message + "\n").utf8))
        exit(code)
    }
}

/// Serializes the stub's outbound request ids and the continuations awaiting their replies.
actor ACPPeer {
    private var nextID = 0
    private var pending: [Int: CheckedContinuation<JSONValue, Never>] = [:]

    func nextOutboundID() -> Int { nextID += 1; return nextID }

    func awaitReply(id: Int) async -> JSONValue {
        await withCheckedContinuation { continuation in pending[id] = continuation }
    }

    func resolve(id: Int, result: JSONValue) {
        pending.removeValue(forKey: id)?.resume(returning: result)
    }
}
