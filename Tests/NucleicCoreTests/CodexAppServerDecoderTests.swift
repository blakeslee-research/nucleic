import Testing

@testable import NucleicCore

/// `CodexAppServerDecoder`: app-server notifications → normalized `AgentEvent` kinds
/// (ADAPTERS §2.5). Inputs here are **source-shaped synthetic** payloads built from the
/// confirmed `openai/codex` wire contract (`v2/{item,turn}.rs`, tagged camelCase items);
/// they become byte-level golden fixtures once a live `codex` capture lands (M3).
@Suite struct CodexAppServerDecoderTests {
    private func tags(_ decoded: [CodexAppServerDecoder.Decoded]) -> [String] {
        decoded.map(\.kind.tag)
    }

    @Test func threadStartedBecomesSessionStarted() {
        let decoder = CodexAppServerDecoder()
        let out = decoder.decode(
            method: "thread/started",
            params: ["thread": ["id": "th_123", "model": "gpt-5-codex", "cwd": "/repo"]])
        #expect(out.count == 1)
        guard case .sessionStarted(let s) = out[0].kind else { Issue.record("not sessionStarted"); return }
        #expect(s.backendSessionID == "th_123")
        #expect(s.model == "gpt-5-codex")
        #expect(s.cwd == "/repo")

        // Re-announced thread/started (resume) is suppressed.
        #expect(decoder.decode(method: "thread/started", params: ["thread": ["id": "th_123"]]).isEmpty)
    }

    @Test func agentMessageCompletedIsFullAssistantText() {
        let decoder = CodexAppServerDecoder()
        // started carries empty text → no event; completed carries the final text.
        #expect(decoder.decode(
            method: "item/started",
            params: ["item": ["type": "agentMessage", "id": "m1", "text": ""]]).isEmpty)
        let out = decoder.decode(
            method: "item/completed",
            params: ["item": ["type": "agentMessage", "id": "m1", "text": "All done."]])
        guard case .assistantText(let chunk) = out.first?.kind else { Issue.record("not assistantText"); return }
        #expect(chunk.text == "All done.")
        #expect(chunk.isPartial == false)
    }

    @Test func agentMessageDeltaIsPartial() {
        let decoder = CodexAppServerDecoder()
        let out = decoder.decode(
            method: "item/agentMessage/delta", params: ["itemId": "m1", "delta": "Hel"])
        guard case .assistantText(let chunk) = out.first?.kind else { Issue.record("not assistantText"); return }
        #expect(chunk.text == "Hel")
        #expect(chunk.isPartial == true)
        #expect(chunk.messageID == "m1")
    }

    @Test func reasoningBecomesThinking() {
        let decoder = CodexAppServerDecoder()
        let out = decoder.decode(
            method: "item/completed",
            params: ["item": ["type": "reasoning", "id": "r1",
                              "summary": ["Plan the fix"], "content": ["Edit auth.swift"]]])
        guard case .thinking(let chunk) = out.first?.kind else { Issue.record("not thinking"); return }
        #expect(chunk.text == "Plan the fix\nEdit auth.swift")
    }

    @Test func commandExecutionStartsThenCompletesWithResult() {
        let decoder = CodexAppServerDecoder()
        let started = decoder.decode(
            method: "item/started",
            params: ["item": ["type": "commandExecution", "id": "c1",
                              "command": "ls -la", "cwd": "/repo", "status": "inProgress"]])
        #expect(tags(started) == ["toolCallStarted"])
        guard case .toolCallStarted(let call) = started[0].kind else { Issue.record("not toolCallStarted"); return }
        #expect(call.name == "Bash")
        #expect(call.input["command"]?.stringValue == "ls -la")

        let completed = decoder.decode(
            method: "item/completed",
            params: ["item": ["type": "commandExecution", "id": "c1", "command": "ls -la",
                              "status": "completed", "exitCode": 0, "aggregatedOutput": "a\nb"]])
        // No re-announce of toolCallStarted (dedup by id).
        #expect(tags(completed) == ["toolCallCompleted", "toolResult"])
        guard case .toolResult(let result) = completed[1].kind else { Issue.record("not toolResult"); return }
        #expect(result.isError == false)
        #expect(result.content.stringValue == "a\nb")
    }

    @Test func commandExecutionNonZeroExitIsError() {
        let decoder = CodexAppServerDecoder()
        let out = decoder.decode(
            method: "item/completed",
            params: ["item": ["type": "commandExecution", "id": "c9", "command": "false",
                              "status": "failed", "exitCode": 1]])
        // started + completed + result, since item/started was never seen for c9.
        #expect(tags(out) == ["toolCallStarted", "toolCallCompleted", "toolResult"])
        guard case .toolResult(let result) = out[2].kind else { Issue.record("not toolResult"); return }
        #expect(result.isError == true)
    }

    @Test func fileChangeEmitsOnePerChangeWithKinds() {
        let decoder = CodexAppServerDecoder()
        let out = decoder.decode(
            method: "item/completed",
            params: ["item": ["type": "fileChange", "id": "f1", "status": "completed",
                              "changes": [
                                  ["path": "new.swift", "kind": "add", "diff": "+x"],
                                  ["path": "mod.swift", "kind": "update", "diff": "~x"],
                                  ["path": "gone.swift", "kind": "delete", "diff": "-x"],
                                  ["path": "to.swift", "kind": "update", "movePath": "from.swift", "diff": ""],
                              ]]])
        #expect(out.count == 4)
        let changes: [(String, FileChange.ChangeKind)] = out.compactMap {
            guard case .fileChange(let fc) = $0.kind else { return nil }
            return (fc.path, fc.kind)
        }
        #expect(changes.count == 4)
        #expect(changes[0] == ("new.swift", .add))
        #expect(changes[1] == ("mod.swift", .update))
        #expect(changes[2] == ("gone.swift", .delete))
        #expect(changes[3] == ("to.swift", .rename))
    }

    @Test func declinedFileChangeEmitsNothing() {
        let decoder = CodexAppServerDecoder()
        let out = decoder.decode(
            method: "item/completed",
            params: ["item": ["type": "fileChange", "id": "f2", "status": "declined",
                              "changes": [["path": "x.swift", "kind": "add", "diff": ""]]]])
        #expect(out.isEmpty)
    }

    @Test func tokenUsageBecomesUsage() {
        let decoder = CodexAppServerDecoder()
        let out = decoder.decode(
            method: "thread/tokenUsage/updated",
            params: ["tokenUsage": ["last": [
                "inputTokens": 100, "cachedInputTokens": 20,
                "outputTokens": 50, "reasoningOutputTokens": 10]]])
        guard case .usage(let usage) = out.first?.kind else { Issue.record("not usage"); return }
        #expect(usage.inputTokens == 100)
        #expect(usage.cachedInputTokens == 20)
        #expect(usage.outputTokens == 50)
        #expect(usage.reasoningTokens == 10)
        #expect(usage.contextInputTokens == 120)
        #expect(usage.costUSD == nil)
    }

    @Test func turnCompletedAndFailed() {
        let decoder = CodexAppServerDecoder()
        let completed = decoder.decode(
            method: "turn/completed", params: ["turn": ["id": "t1", "status": "completed"]])
        guard case .turnCompleted(let tc) = completed.first?.kind else { Issue.record("not turnCompleted"); return }
        #expect(tc.stopReason == "completed")

        let failed = CodexAppServerDecoder().decode(
            method: "turn/failed", params: ["error": ["message": "model error"]])
        guard case .error(let err) = failed.first?.kind else { Issue.record("not error"); return }
        #expect(err.message == "model error")
        #expect(err.recoverable == false)
    }

    @Test func userMessageItemIsSkipped() {
        let decoder = CodexAppServerDecoder()
        let out = decoder.decode(
            method: "item/completed",
            params: ["item": ["type": "userMessage", "id": "u1", "content": []]])
        #expect(out.isEmpty)
    }

    @Test func unknownNotificationPassesThroughAsRaw() {
        let decoder = CodexAppServerDecoder()
        let out = decoder.decode(method: "thread/somethingNew", params: ["a": 1])
        #expect(tags(out) == ["raw"])
        #expect(out[0].nativeType == "thread/somethingNew")
    }
}
