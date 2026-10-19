import Foundation
import Testing
@testable import NucleicCore

/// Fake provider protocols over real stdio. Real Claude flag semantics remain a separate gate.
@Suite(.serialized)
struct BackendPrewarmContractTests {
    private func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("prewarm-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "native".write(to: dir.appendingPathComponent("native"), atomically: true, encoding: .utf8)
        return dir
    }
    private func request(_ dir: URL) -> AgentPrewarmRequest {
        let id = SessionID(rawValue: "prewarm-contract")
        return AgentPrewarmRequest(identity: .init(
            sessionID: id, ownerGeneration: 3, workspaceGeneration: 9, transcriptCursor: 12,
            worktree: dir.path, nativePath: dir.appendingPathComponent("native").path,
            nativeRevision: "native", backendSessionID: "thread-1"), run: RunSpec(
                sessionID: id, worktree: dir.path, prompt: AgentInput(parts: []), model: "fake"))
    }
    private func resume(_ request: AgentPrewarmRequest) -> ResumeSpec {
        ResumeSpec(sessionID: request.identity.sessionID, backendSessionID: "thread-1",
                   worktree: request.run.worktree, prompt: AgentInput(text: "continue"), model: "fake")
    }
    private func script(_ source: String, in dir: URL) throws -> String {
        let path = dir.appendingPathComponent("provider")
        try source.write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        return path.path
    }
    private func contents(_ name: String, in dir: URL) -> String {
        (try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)) ?? ""
    }
    /// The fake writes its argv asynchronously after launch, and truncates before writing, so poll for every flag.
    private func awaitArguments(in dir: URL, containing flags: [String]) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            let text = contents("arguments", in: dir)
            if flags.allSatisfy({ text.contains($0) }) { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private let codex = #"""
    #!/bin/sh
    echo $$ >> launches
    while IFS= read -r line; do
      printf '%s\n' "$line" >> requests
      id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
      method=$(printf '%s' "$line" | sed -n 's/.*"method":"\([^"]*\)".*/\1/p')
      case "$method" in
        initialize) printf '%s\n' "{\"id\":$id,\"result\":{}}" ;;
        thread/resume) printf '%s\n' "{\"id\":$id,\"result\":{\"thread\":{\"id\":\"thread-1\"},\"model\":\"fake\"}}" ;;
        turn/start)
          printf '%s\n' "{\"id\":$id,\"result\":{\"turn\":{\"id\":\"turn-1\"}}}"
          printf '%s\n' '{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-1","status":"completed"}}}' ;;
        initialized) ;;
        *) [ -n "$id" ] && printf '%s\n' "{\"id\":$id,\"result\":{}}" ;;
      esac
    done
    """#

    @Test(.timeLimit(.minutes(1))) func codexInitializesWithoutTurnAndReusesProcess() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = CodexAppServerBackend(configuration: .init(executable: try script(codex, in: dir)))
        let r = request(dir)
        let handle = try await backend.prewarm(for: r)
        let before = contents("requests", in: dir)
        #expect(before.contains("initialize"))
        #expect(before.contains("thread/resume"))
        #expect(!before.contains("turn/start"))
        await #expect(throws: AgentPrewarmError.self) { _ = try await backend.prewarm(for: r) }
        await #expect(throws: AgentPrewarmError.self) {
            try await backend.promote(handle, claimedGeneration: 3)
        }
        #expect(!contents("requests", in: dir).contains("turn/start"))
        try await backend.promote(handle, claimedGeneration: 4)
        #expect(!contents("requests", in: dir).contains("turn/start"))
        for try await _ in backend.resume(resume(r)) {}
        #expect(contents("requests", in: dir).contains("turn/start"))
        #expect(contents("launches", in: dir).split(separator: "\n").count == 1)
        await backend.shutdown()
    }

    @Test(.timeLimit(.minutes(1))) func changedNativeFileRefusesPromotion() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = CodexAppServerBackend(configuration: .init(executable: try script(codex, in: dir)))
        let r = request(dir)
        let handle = try await backend.prewarm(for: r)
        try "changed".write(toFile: r.identity.nativePath, atomically: true, encoding: .utf8)
        await #expect(throws: AgentPrewarmError.self) {
            try await backend.promote(handle, claimedGeneration: 4)
        }
        await backend.discard(handle)
        #expect(!contents("requests", in: dir).contains("turn/start"))
    }

    @Test(.timeLimit(.minutes(1))) func claudeHoldsStdinAndAllFakeActivityUntilClaim() async throws {
        let previous = UserDefaults.standard.object(forKey: ClaudePrewarmSettings.defaultsKey)
        UserDefaults.standard.set(true, forKey: ClaudePrewarmSettings.defaultsKey)
        defer { UserDefaults.standard.set(previous, forKey: ClaudePrewarmSettings.defaultsKey) }
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = #"""
        #!/bin/sh
        echo $$ >> launches
        printf '%s\n' "$@" > arguments
        IFS= read -r first || exit 4
        printf '%s\n' "$first" > input
        echo output >> activity
        printf '%s\n' '{"type":"system","subtype":"init","session_id":"thread-1","model":"fake","cwd":"/tmp","tools":["Read"]}'
        echo hook >> activity
        echo tool >> activity
        printf '%s\n' '{"type":"assistant","message":{"content":[{"type":"text","text":"continued"}]}}'
        printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"done","session_id":"thread-1","usage":{"input_tokens":1,"output_tokens":1}}'
        """#
        let backend = ClaudeCodeBackend(configuration: .init(executable: try script(source, in: dir)))
        let r = request(dir)
        let handle = try await backend.prewarm(for: r)
        await awaitArguments(in: dir, containing: ["--resume\nthread-1", "--input-format\nstream-json"])
        #expect(contents("activity", in: dir).isEmpty)
        #expect(contents("input", in: dir).isEmpty)
        #expect(contents("arguments", in: dir).contains("--resume\nthread-1"))
        #expect(contents("arguments", in: dir).contains("--input-format\nstream-json"))
        await #expect(throws: AgentPrewarmError.self) { try await backend.send(AgentInput(text: "early")) }
        await #expect(throws: AgentPrewarmError.self) {
            try await backend.promote(handle, claimedGeneration: 3)
        }
        #expect(contents("activity", in: dir).isEmpty)
        try await backend.promote(handle, claimedGeneration: 4)
        #expect(contents("activity", in: dir).isEmpty)
        var count = 0
        for try await _ in backend.resume(resume(r)) { count += 1 }
        #expect(count > 0)
        #expect(contents("activity", in: dir) == "output\nhook\ntool\n")
        #expect(contents("input", in: dir).contains("continue"))
        #expect(contents("launches", in: dir).split(separator: "\n").count == 1)
        await backend.shutdown()
    }
}
