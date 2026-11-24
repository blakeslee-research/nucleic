import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import HydrangeaVaultExecutorConformance
import Testing

@testable import HydrangeaVault
@testable import HydrangeaVaultTools

// The three agent tools over a real broker and P4's fake executor (credential vault plan §6.2.5 P5 "Tests", §3.4).
//
// What these prove: the tools' shapes and refusals, that every result (error results included) is one text block starting
// with the private marker, that no secret, username, seed, code or filled value is in a result, a log line, an audit draft or
// a description, that the broker's cleaning of the label and the operator reason shows through the tools, that the breaker's
// suspension is reported, and that the SDK's display path reduces a real tool result to its outcome.
//
// What they do not prove: that a real executor's attestation is true (the fake attests what its page says), or the marker
// across a real connection (the display path is `HostMsg.boundingDisplayContent`, which `ConnectionHandler.outboundMessage`
// calls for every frame; `VaultPrivateResultTests` covers each frame kind and `DeepToolContentSyncTests` already runs that
// call on a live connection).
//
// Every call is awaited directly; nothing sleeps and nothing polls, so there is no wait to bound. No test prints or names a
// secret: a failed check names the path.

@Suite("Vault host tools")
struct VaultHostToolsTests {
    typealias Names = VaultHostTools

    static let workspace = ToolsRig.workspace

    static func target(ref: String? = nil, workspace: String = ToolsRig.workspace) -> JSONValue {
        var object: [String: JSONValue] = ["workspace": .string(workspace)]
        if let ref { object["ref"] = .string(ref) }
        return .object(object)
    }

    /// Asserts the one-text-block, marked shape and returns the parsed result.
    static func output(
        _ result: HostToolResult, _ path: String, sourceLocation: SourceLocation = #_sourceLocation
    ) -> ToolOutput? {
        guard let output = ToolOutput(result) else {
            Issue.record("\(path): not one text block of JSON", sourceLocation: sourceLocation)
            return nil
        }
        #expect(output.isMarked, "\(path): not marked", sourceLocation: sourceLocation)
        #expect(
            output.text.utf8.starts(with: VaultPrivateResult.prefix.utf8), "\(path): marker not first",
            sourceLocation: sourceLocation)
        return output
    }

    static func noLeak(
        _ text: String, _ path: String, totp: String?, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(Sentinels.leaks(in: text, totpCode: totp).isEmpty, "\(path): a sentinel form is present", sourceLocation: sourceLocation)
    }

    // MARK: The set

    @Test("the three tools, named as the plan names them, ungated, with no read verb and no secret input")
    func theSet() async throws {
        let rig = try await ToolsRig()
        #expect(rig.tools.map(\.name) == ["credentials_list", "credentials_fill", "credentials_request_operator"])
        #expect(VaultHostTools.listName == "credentials_list")
        #expect(VaultHostTools.fillName == "credentials_fill")
        #expect(VaultHostTools.operatorName == "credentials_request_operator")
        #expect(rig.tools.allSatisfy { !$0.approvalGated && $0.risk == nil && $0.replacesNative.isEmpty })
        #expect(rig.tool(VaultHostTools.fillName)?.longRunning == true)
        // They register as ordinary host tools.
        #expect(throws: Never.self) { _ = try HostToolRegistry(rig.tools) }
        // No input property accepts a secret, a username, a seed or a free-form value (the operator reason is the one text).
        let properties = Set(rig.tools.flatMap { tool -> [String] in
            guard case .object(let schema) = tool.inputSchema, case .object(let props)? = schema["properties"] else {
                return []
            }
            return Array(props.keys)
        })
        #expect(properties == ["origin", "handle", "target", "fields", "submit", "reason"])
        for tool in rig.tools {
            #expect(tool.inputSchema["additionalProperties"] == JSONValue.bool(false), "\(tool.name)")
        }
    }

    // MARK: credentials_list

    @Test("credentials_list with no origin returns handles with a label and a kind, no origins, and nothing of the secret")
    func listHappyPath() async throws {
        let rig = try await ToolsRig()
        let result = await rig.call(Names.listName, [:])
        let list = try #require(Self.output(result, "list"))
        #expect(!list.isError)
        #expect(list.outcome == "listed")
        #expect(list.count == 1)
        let item = try #require(list.credentials.first)
        #expect(item.handle.hasPrefix("vh1_"))
        #expect(item.handle != ToolsRig.entryID.uuidString.lowercased())
        #expect(item.kind == "webLogin")
        #expect(item.grant == "standing")
        #expect(item.fillable)
        // No origin was named, so none is given: the agent learns no site from a bare list.
        #expect(item.origins.isEmpty)
        // The site is named nowhere; the masked username hint (`S***@example.com`, kept by decision) may name its
        // mail domain, which is not the site.
        #expect(!list.text.contains("login.example.com"))
        #expect(!list.text.contains("https://"))
        #expect(!list.text.contains("\"origins\""))
        #expect(item.label == "Sentinel Bank")
        // The username hint, if the broker gives one, is masked: the scan finds no form of the username (nor its local
        // part), and no result holds a secret, seed or code.
        Self.noLeak(list.text, "list", totp: rig.currentTOTPCode)
        Self.noLeak(rig.captured(), "list captured", totp: rig.currentTOTPCode)
        // Nothing the entry's ID or the lease token spelled out.
        #expect(!list.text.contains(ToolsRig.entryID.uuidString.lowercased()))
        #expect(!list.text.contains(ToolsRig.leaseToken))
    }

    @Test("credentials_list filters by origin, and an origin that matches nothing lists nothing")
    func listFiltersByOrigin() async throws {
        let rig = try await ToolsRig()
        let match = try #require(Self.output(
            await rig.call(Names.listName, ["origin": "https://login.example.com"]), "list match"))
        #expect(match.count == 1)
        // With an origin, that origin alone, as the broker gives it: the tool adds none of its own.
        #expect(match.credentials.first?.origins == ["https://login.example.com"])
        #expect(match.credentials.first?.label == "Sentinel Bank")
        #expect(match.credentials.first?.kind == "webLogin")
        let other = try #require(Self.output(
            await rig.call(Names.listName, ["origin": "https://elsewhere.example.net"]), "list other"))
        #expect(other.outcome == "listed")
        #expect(other.count == 0)
        #expect(other.credentials.isEmpty)
        // No origin the request did not name and the entry does not carry.
        #expect(!other.text.contains("login.example.com"))
    }

    @Test("a label is cut to 64 characters and stripped of control and markup characters (decision w), once")
    func labelIsCleaned() async throws {
        let dirty = "Bank <b>work</b> `x` [y] {z} | #1 *bold*\u{0007}\u{200E} " + String(repeating: "L", count: 120)
        let rig = try await ToolsRig(label: dirty)
        let list = try #require(Self.output(await rig.call(Names.listName, [:]), "list"))
        let label = try #require(list.credentials.first?.label)
        #expect(label.count <= 64)
        for forbidden in "<>`[]{}|#*" { #expect(!label.contains(forbidden), "markup character in the label") }
        #expect(label.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7f && !(0x80...0x9f).contains($0.value) })
        #expect(label.hasPrefix("Bank"))
        // The tool adds nothing of its own: what the broker cleaned is what the agent reads.
        #expect(list.text.contains(label))
    }

    // MARK: credentials_fill

    @Test("credentials_fill fills through the broker and the fake and answers an outcome only")
    func fillHappyPath() async throws {
        let rig = try await ToolsRig()
        let handle = try #require(await rig.handle())
        let result = await rig.call(
            Names.fillName, ["handle": .string(handle), "target": Self.target(), "fields": ["password"], "submit": false])
        let fill = try #require(Self.output(result, "fill"))
        #expect(!fill.isError)
        #expect(fill.outcome == "filled")
        #expect(fill.filled == ["password"])
        #expect(fill.reason == nil)
        #expect(fill.auditID == nil)
        #expect(!fill.suspended)
        // The value reached the executor's page, and nothing the agent can read carries it.
        #expect(await rig.fake.holds(Sentinels.password, in: .password))
        Self.noLeak(fill.text, "fill", totp: rig.currentTOTPCode)
        Self.noLeak(rig.captured(), "fill captured", totp: rig.currentTOTPCode)
        Self.noLeak(String(describing: fill.json) + String(reflecting: result), "fill described", totp: rig.currentTOTPCode)
        // No origin, handle, label or audit number in a fill's answer: only the outcome and the field names.
        #expect(!fill.text.contains("example.com"))
        #expect(!fill.text.contains(handle))
        let keys = Set((fill.json.objectValue ?? [:]).keys)
        #expect(keys.isSubset(of: ["private", "outcome", "filled", "reason", "suspended"]))
    }

    @Test("`ref: \"focused\"`, an empty ref and no ref all name the focused element")
    func focusedRefs() async throws {
        let refs: [String?] = [nil, "focused", ""]
        for ref in refs {
            // A fresh rig each time: the entry's limits and the fake's page start clean.
            let rig = try await ToolsRig()
            let handle = try #require(await rig.handle())
            let result = await rig.call(
                Names.fillName, ["handle": .string(handle), "target": Self.target(ref: ref), "submit": false])
            let fill = try #require(Self.output(result, "fill ref"))
            #expect(fill.outcome == "filled")
        }
    }

    @Test("a handle that names nothing is refused entryUnavailable, and so is another lease's handle")
    func unknownHandles() async throws {
        let rig = try await ToolsRig()
        let unknown = try #require(Self.output(
            await rig.call(Names.fillName, ["handle": "vh1_aaaaaaaaaaaaaaaaaaaaaaaaaa", "target": Self.target()]),
            "unknown handle"))
        #expect(unknown.outcome == "refused")
        #expect(unknown.reason == "entryUnavailable")
        #expect(!unknown.isError)
        // A handle made for one lease does not work on another.
        let handle = try #require(await rig.handle(token: "lease-a"))
        let crossed = try #require(Self.output(
            await rig.call(Names.fillName, ["handle": .string(handle), "target": Self.target()], token: "lease-b"),
            "crossed handle"))
        #expect(crossed.reason == "entryUnavailable")
        #expect(await rig.fake.fieldsSetCount() == 0)
    }

    @Test("a workspace outside the session is refused workspaceNotAllowed, before any executor is contacted")
    func workspaceOutsideTheSession() async throws {
        let rig = try await ToolsRig()
        let handle = try #require(await rig.handle())
        let result = await rig.call(
            Names.fillName, ["handle": .string(handle), "target": Self.target(workspace: "workspace-of-someone-else")])
        let fill = try #require(Self.output(result, "workspace"))
        #expect(fill.outcome == "refused")
        #expect(fill.reason == "workspaceNotAllowed")
        #expect(fill.filled.isEmpty)
        #expect(await rig.fake.fieldsSetCount() == 0)
        Self.noLeak(fill.text, "workspace", totp: rig.currentTOTPCode)
    }

    @Test("a refusal on the page's origin carries its code, fills nothing and leaks nothing")
    func originRefusal() async throws {
        let rig = try await ToolsRig(
            page: .otherOrigin(top: "https://evil.example.net", frame: "https://evil.example.net"))
        let handle = try #require(await rig.handle())
        let fill = try #require(Self.output(
            await rig.call(Names.fillName, ["handle": .string(handle), "target": Self.target()]), "origin"))
        #expect(fill.outcome == "refused")
        #expect(fill.reason == "originMismatch")
        #expect(fill.filled.isEmpty)
        #expect(!fill.suspended)
        #expect(await rig.fake.fieldsSetCount() == 0)
        #expect(!fill.text.contains("evil.example.net"))
        Self.noLeak(fill.text + rig.captured(), "origin", totp: rig.currentTOTPCode)
    }

    @Test("three misfills suspend the session, the tool reports it, and the next call is refused vaultSuspended")
    func threeMisfillsSuspend() async throws {
        let rig = try await ToolsRig(
            page: .otherOrigin(top: "https://evil.example.net", frame: "https://evil.example.net"))
        let handle = try #require(await rig.handle())
        var tripped = false
        for attempt in 1...3 {
            let fill = try #require(Self.output(
                await rig.call(Names.fillName, ["handle": .string(handle), "target": Self.target()]), "misfill \(attempt)"))
            #expect(fill.reason == "originMismatch", "attempt \(attempt)")
            tripped = tripped || fill.suspended
        }
        #expect(tripped, "no result reported the suspension")
        #expect(await rig.broker.isSuspended("tool-session-1"))
        let after = try #require(Self.output(
            await rig.call(Names.fillName, ["handle": .string(handle), "target": Self.target()]), "after"))
        #expect(after.outcome == "refused")
        #expect(after.reason == "vaultSuspended")
        #expect(after.suspended)
        #expect(await rig.fake.fieldsSetCount() == 0)
        Self.noLeak(rig.captured(), "breaker", totp: rig.currentTOTPCode)
    }

    @Test("a per-use fill asks the host's approval port, and a denial is approvalDenied")
    func perUseFillAsksTheApprovalPort() async throws {
        let asked = ToolsRecorder<ApprovalRequest>()
        let rig = try await ToolsRig(
            mode: .perUse,
            approvals: { request in
                asked.append(request)
                return .deny(reason: "no")
            })
        let handle = try #require(await rig.handle())
        let fill = try #require(Self.output(
            await rig.call(Names.fillName, ["handle": .string(handle), "target": Self.target()]), "per-use"))
        #expect(fill.outcome == "refused")
        #expect(fill.reason == "approvalDenied")
        #expect(asked.values.count == 1)
        #expect(asked.values.first?.toolName == "credentials_fill")
        #expect(await rig.fake.fieldsSetCount() == 0)
        let card = String(describing: asked.values.first as Any)
        Self.noLeak(card, "approval card", totp: rig.currentTOTPCode)
    }

    // MARK: credentials_request_operator

    @Test("credentials_request_operator hands the workspace over, with a capped, cleaned reason, and answers an outcome only")
    func operatorHandoff() async throws {
        let rig = try await ToolsRig()
        let handle = try #require(await rig.handle())
        let reason = "\u{202E}Please <b>log in</b> `now` [x] | " + Sentinels.reason + "\u{0000}\n\t  \u{200B}\u{0007}"
            + String(repeating: "x", count: 400)
        let result = await rig.call(
            Names.operatorName, ["handle": .string(handle), "target": Self.target(), "reason": .string(reason)])
        let handed = try #require(Self.output(result, "operator"))
        #expect(!handed.isError)
        #expect(handed.outcome == "handedToOperator")
        #expect(handed.filled.isEmpty)
        // The port got the workspace and a prompt; the prompt carries the reason cut and cleaned.
        #expect(rig.operatorWorkspaces.values == [ToolsRig.workspace])
        let prompt = try #require(rig.operatorPrompts.values.first)
        for forbidden in "<>`[]|" { #expect(!prompt.contains(forbidden), "markup character in the prompt") }
        // The broker's own template has one newline before the reason; nothing else is a control character.
        #expect(!prompt.unicodeScalars.contains { $0.value < 0x20 && $0.value != 0x0a })
        #expect(prompt.unicodeScalars.filter { $0.value == 0x0a }.count <= 1)
        #expect(!prompt.unicodeScalars.contains { [0x202E, 0x200B, 0x200E].contains($0.value) })
        #expect(!prompt.contains(String(repeating: "x", count: 161)), "the reason is not capped")
        #expect(prompt.contains("Please"))
        // The answer repeats nothing of the reason, and the reason is in no log line and no audit event.
        #expect(!handed.text.contains("Please"))
        #expect(!handed.text.contains(Sentinels.reason))
        #expect(!rig.logs.values.joined().contains(Sentinels.reason))
        #expect(!rig.audits.values.map { String(describing: $0) + String(reflecting: $0) }.joined().contains(Sentinels.reason))
        Self.noLeak(handed.text + rig.captured(), "operator", totp: rig.currentTOTPCode)
    }

    @Test("the operator tool works with no handle, and an empty reason is allowed but a missing one is not")
    func operatorWithoutHandle() async throws {
        let rig = try await ToolsRig()
        let bare = try #require(Self.output(
            await rig.call(Names.operatorName, ["target": Self.target(), "reason": ""]), "no handle"))
        #expect(bare.outcome == "handedToOperator")
        let missing = try #require(Self.output(
            await rig.call(Names.operatorName, ["target": Self.target()]), "no reason"))
        #expect(missing.reason == VaultHostTools.invalidInputReason)
        #expect(missing.isError)
    }

    @Test("an operator request into another session's workspace is refused and the port is not called")
    func operatorWorkspaceCheck() async throws {
        let rig = try await ToolsRig()
        let result = try #require(Self.output(
            await rig.call(
                Names.operatorName, ["target": Self.target(workspace: "workspace-of-someone-else"), "reason": "hello"]),
            "operator workspace"))
        #expect(result.outcome == "refused")
        #expect(result.reason == "workspaceNotAllowed")
        #expect(rig.operatorPrompts.values.isEmpty)
    }

    // MARK: Input that is not of the documented shape

    @Test("input of the wrong shape is refused invalidInput, marked, and the broker is never called")
    func invalidInputs() async throws {
        let rig = try await ToolsRig()
        let handle = try #require(await rig.handle())
        let auditsBefore = rig.audits.values.count
        // One statement per case, so each literal is checked against `JSONValue` on its own.
        var cases: [(String, JSONValue)] = []
        func add(_ name: String, _ arguments: JSONValue) { cases.append((name, arguments)) }
        let long = String(repeating: "h", count: 129)
        let longRef = String(repeating: "r", count: 257)
        add(Names.listName, ["origin": 5])
        add(Names.listName, ["password": "SENTINEL-PASSWORD-7f3a"])
        add(Names.listName, .string("origin"))
        add(Names.fillName, [:])
        add(Names.fillName, ["handle": .string(handle)])
        add(Names.fillName, ["handle": 7, "target": Self.target()])
        add(Names.fillName, ["handle": .string(handle), "target": "workspace-fake"])
        add(Names.fillName, ["handle": .string(handle), "target": [:]])
        add(Names.fillName, ["handle": .string(handle), "target": Self.target(), "password": "SENTINEL-PASSWORD-7f3a"])
        add(Names.fillName, ["handle": .string(handle), "target": Self.target(), "value": "x"])
        add(Names.fillName, ["handle": .string(handle), "target": ["workspace": "w", "text": "x"]])
        add(Names.fillName, ["handle": .string(handle), "target": Self.target(), "fields": ["pin"]])
        add(Names.fillName, ["handle": .string(handle), "target": Self.target(), "fields": []])
        add(Names.fillName, ["handle": .string(handle), "target": Self.target(), "fields": "password"])
        add(Names.fillName, ["handle": .string(handle), "target": Self.target(), "submit": "yes"])
        add(Names.fillName, ["handle": .string(long), "target": Self.target()])
        add(Names.fillName, ["handle": .string(handle), "target": Self.target(ref: longRef)])
        add(Names.operatorName, ["target": Self.target(), "reason": 3])
        add(Names.operatorName, ["target": Self.target(), "reason": "x", "text": "y"])
        add(Names.operatorName, ["reason": "x"])
        for (index, (name, arguments)) in cases.enumerated() {
            let result = await rig.call(name, arguments)
            let output = try #require(Self.output(result, "invalid case \(index)"))
            #expect(output.isError, "case \(index)")
            #expect(output.outcome == "refused", "case \(index)")
            #expect(output.reason == VaultHostTools.invalidInputReason, "case \(index)")
            #expect(output.filled.isEmpty, "case \(index)")
            // The refusal says nothing of the input: no echo of what was sent.
            #expect(!output.text.contains("SENTINEL"), "case \(index)")
        }
        #expect(rig.audits.values.count == auditsBefore, "the broker was called")
        #expect(await rig.fake.fieldsSetCount() == 0)
        #expect(rig.operatorPrompts.values.isEmpty)
    }

    @Test("a duplicate field name is taken once, and a null optional is absent")
    func lenientButClosedInput() async throws {
        let rig = try await ToolsRig()
        let handle = try #require(await rig.handle())
        let fill = try #require(Self.output(
            await rig.call(
                Names.fillName,
                ["handle": .string(handle), "target": Self.target(), "fields": ["password", "password"], "submit": .null]),
            "dup"))
        #expect(fill.outcome == "filled")
        #expect(fill.filled == ["password"])
    }

    @Test("a session the host cannot resolve is refused vaultDisabled without calling the broker")
    func noSession() async throws {
        let rig = try await ToolsRig()
        let handle = try #require(await rig.handle())
        rig.session.set(nil)
        var calls: [(String, JSONValue)] = []
        calls.append((Names.listName, [:]))
        calls.append((Names.fillName, ["handle": .string(handle), "target": Self.target()]))
        calls.append((Names.operatorName, ["target": Self.target(), "reason": "r"]))
        for (name, arguments) in calls {
            let output = try #require(Self.output(await rig.call(name, arguments), "\(name) without a session"))
            #expect(output.isError)
            #expect(output.outcome == "refused")
            #expect(output.reason == "vaultDisabled")
        }
        #expect(await rig.fake.fieldsSetCount() == 0)
        #expect(rig.operatorPrompts.values.isEmpty)
    }

    // MARK: The display path

    @Test("a real tool result is reduced to its outcome in a live batch, a snapshot and a transcript chunk")
    func realResultsAreReducedOnTheWire() async throws {
        let rig = try await ToolsRig()
        let handle = try #require(await rig.handle())
        let listResult = await rig.call(Names.listName, [:])
        let fillResult = await rig.call(
            Names.fillName, ["handle": .string(handle), "target": Self.target(), "submit": false])
        let sid = SessionID(rawValue: "tool-session-1")
        let at = Date(timeIntervalSince1970: 1)
        func event(_ seq: UInt64, _ id: String, _ result: HostToolResult) -> AgentEvent {
            AgentEvent(
                sessionID: sid, seq: seq, at: at, backend: .claudeCode, nativeType: nil,
                kind: .toolResult(ToolResult(
                    toolCallID: id, content: .array(result.content), isError: result.isError)))
        }
        let events = [event(1, "toolu_list", listResult), event(2, "toolu_fill", fillResult)]
        let listText = try #require(ToolOutput(listResult)?.text)
        let handleText = try #require(ToolOutput(listResult)?.credentials.first?.handle)

        func check(_ reduced: [AgentEvent], _ path: String) throws {
            #expect(reduced.map(\.seq) == [1, 2], "\(path)")
            var texts: [String] = []
            for event in reduced {
                guard case .toolResult(let result) = event.kind, let text = result.content[0]?["text"]?.stringValue else {
                    Issue.record("\(path): not a tool result"); return
                }
                texts.append(text)
                #expect(result.isError == false, "\(path)")
            }
            #expect(texts[0] == "{\"private\":true,\"outcome\":\"listed\",\"count\":1}", "\(path)")
            #expect(texts[1] == "{\"private\":true,\"outcome\":\"filled\"}", "\(path)")
            let encoded = String(decoding: try JSONEncoder().encode(reduced), as: UTF8.self)
            #expect(!encoded.contains(handleText), "\(path): the handle is on the wire")
            #expect(!encoded.contains("login.example.com"), "\(path): an origin is on the wire")
            #expect(!encoded.contains("Sentinel Bank"), "\(path): a label is on the wire")
            #expect(!encoded.contains(listText), "\(path): the full list is on the wire")
            Self.noLeak(encoded, path, totp: rig.currentTOTPCode)
        }

        let (live, liveReport) = HostMsg.events(EventBatch(sessionID: sid, events: events)).boundingDisplayContent()
        guard case .events(let batch) = live else { Issue.record("live: not an events batch"); return }
        try check(batch.events, "live")
        #expect(liveReport.reducedPrivateResults == 2)

        let summary = WireSessionSummary(
            sessionID: sid, projectID: "p1", projectName: "ProjA", backend: .claudeCode, status: .running,
            title: "vault", branch: "nucleic/vault", lastSeq: 2,
            diffStat: DiffStat(filesChanged: 0, added: 0, removed: 0),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000), appFacets: nil)
        let (snap, snapReport) = HostMsg.snapshot(
            SessionSnapshot(summary: summary, recentEvents: events, pendingApprovals: [], cursor: 2)).boundingDisplayContent()
        guard case .snapshot(let state) = snap else { Issue.record("snapshot: wrong kind"); return }
        try check(state.recentEvents, "snapshot")
        #expect(snapReport.reducedPrivateResults == 2)

        let (chunked, chunkReport) = HostMsg.transcriptChunk(
            TranscriptChunk(requestID: "fetch-1", sessionID: sid, batchIndex: 0, events: events)).boundingDisplayContent()
        guard case .transcriptChunk(let chunk) = chunked else { Issue.record("chunk: wrong kind"); return }
        try check(chunk.events, "transcript chunk")
        #expect(chunkReport.reducedPrivateResults == 2)
    }

    // MARK: No audit number, and what the list says

    @Test("no result of any tool, success or refusal, carries an audit number")
    func noAuditIDInAnyResult() async throws {
        let rig = try await ToolsRig()
        let handle = try #require(await rig.handle())
        var results: [(String, HostToolResult)] = []
        results.append(("list", await rig.call(Names.listName, [:])))
        results.append(("list origin", await rig.call(Names.listName, ["origin": "https://login.example.com"])))
        results.append((
            "fill", await rig.call(Names.fillName, ["handle": .string(handle), "target": Self.target(), "submit": false])))
        results.append((
            "fill unknown handle",
            await rig.call(Names.fillName, ["handle": "vh1_aaaaaaaaaaaaaaaaaaaaaaaaaa", "target": Self.target()])))
        results.append((
            "fill workspace",
            await rig.call(Names.fillName, ["handle": .string(handle), "target": Self.target(workspace: "w-other")])))
        results.append((
            "operator",
            await rig.call(Names.operatorName, ["handle": .string(handle), "target": Self.target(), "reason": "r"])))
        results.append(("invalid", await rig.call(Names.fillName, [:])))
        // The broker did audit these calls (the audit exists; only the number is not handed to the agent).
        #expect(!rig.audits.values.isEmpty)
        for (path, result) in results {
            let output = try #require(Self.output(result, path))
            #expect(output.auditID == nil, "\(path)")
            #expect(output.json["auditID"] == nil, "\(path)")
            #expect(!output.text.lowercased().contains("audit"), "\(path)")
        }
    }

    @Test("the list is label and kind per handle with no origin given, and that origin alone when one is")
    func listShapes() async throws {
        let rig = try await ToolsRig()
        let bare = try #require(Self.output(await rig.call(Names.listName, [:]), "bare list"))
        let bareItem = try #require(bare.credentials.first)
        #expect(bareItem.label == "Sentinel Bank")
        #expect(bareItem.kind == "webLogin")
        #expect(bareItem.origins.isEmpty)
        #expect(bare.json["credentials"]?.arrayValue?.first?["origins"] == nil)
        // No site (the masked username hint may name its mail domain, which is not the site).
        #expect(!bare.text.contains("login.example.com"))
        #expect(!bare.text.contains("https://"))

        let asked = try #require(Self.output(
            await rig.call(Names.listName, ["origin": "https://LOGIN.example.com/path?q=1"]), "asked list"))
        let item = try #require(asked.credentials.first)
        #expect(item.origins == ["https://login.example.com"])
        #expect(item.handle == bareItem.handle)
        #expect(item.label == "Sentinel Bank")
        // A site the entry is not for names nothing: no entry, and the asked origin is not echoed.
        let other = try #require(Self.output(
            await rig.call(Names.listName, ["origin": "https://elsewhere.example.net"]), "other list"))
        #expect(other.credentials.isEmpty)
        #expect(!other.text.contains("elsewhere"))
    }

    @Test("the list tool's text tells the agent to pass the site it is on")
    func listDescriptionAsksForTheSite() async throws {
        let rig = try await ToolsRig()
        let tool = try #require(rig.tool(Names.listName))
        #expect(tool.description.contains("origin"))
        #expect(tool.description.contains("site you are on"))
        let origin = tool.inputSchema["properties"]?["origin"]?["description"]?.stringValue ?? ""
        #expect(origin.contains("site you are on"))
    }

    @Test("the tool names are the ones the display path recognises")
    func namesMatchTheDisplayPath() async throws {
        let rig = try await ToolsRig()
        #expect(rig.tools.map(\.name) == VaultPrivateResult.toolNames)
        for tool in rig.tools {
            #expect(VaultPrivateResult.isVaultToolName(tool.name), "\(tool.name)")
        }
    }

    @Test("an unmarked tool result of another tool is untouched by the same path")
    func otherToolsAreUntouched() {
        let sid = SessionID(rawValue: "tool-session-1")
        let plain = AgentEvent(
            sessionID: sid, seq: 1, at: Date(timeIntervalSince1970: 1), backend: .claudeCode, nativeType: nil,
            kind: .toolResult(ToolResult(
                toolCallID: "toolu_other", content: .array(HostToolResult.text("{\"outcome\":\"filled\"}").content),
                isError: false)))
        let (message, report) = HostMsg.events(EventBatch(sessionID: sid, events: [plain])).boundingDisplayContent()
        guard case .events(let batch) = message else { Issue.record("wrong kind"); return }
        #expect(batch.events == [plain])
        #expect(report.isEmpty)
    }
}
