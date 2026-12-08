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

    // MARK: credentials_list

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

    // MARK: credentials_request_operator

    // MARK: Input that is not of the documented shape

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

}
