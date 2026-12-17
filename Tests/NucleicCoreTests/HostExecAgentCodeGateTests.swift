import Foundation
import Testing

@testable import NucleicCore

/// The `host_exec` gate's agent-code rule, end to end through `NucleicPlatformTools`: code the agent
/// wrote is refused on the host in any language, even in Auto. Only a stated `host_state` gets a
/// person a card, which Auto never answers, "Allow for Session" never covers, and an unattended
/// chat denies after a timeout. Every refusal says it covers the goal, not the spelling.
@Suite("host_exec agent code: the gate", .serialized)
struct HostExecAgentCodeGateTests {
    /// Judges every finding the agent's (or none), so the gate is tested apart from the files.
    struct FakeProvenance: HostExecProvenanceChecking {
        let why: String?
        func agentCode(
            in findings: [HostExecAgentCode.Finding], context: HostExecProvenanceContext
        ) async -> [HostExecAgentCodeJudgement] {
            guard let why else { return [] }
            return findings.map { HostExecAgentCodeJudgement(finding: $0, why: why) }
        }
    }

    static let allSandboxes = HostExecPolicy.AgentSandboxes(
        runsInContainer: true, scratchContainers: true, linuxVM: true, macVM: true)

    private func makeTools(
        agentsCode: Bool = true, timeout: Duration = .seconds(600)
    ) -> (NucleicPlatformTools, ApprovalCoordinator) {
        let approvals = ApprovalCoordinator()
        let tools = NucleicPlatformTools(
            configuration: NucleicPlatformToolConfiguration(
                agentCodeProvenance: FakeProvenance(why: agentsCode ? "it is untracked in the worktree" : nil),
                unattendedAgentCodeTimeout: timeout),
            processHost: ProcessHost(), containerManager: nil, macVMManager: nil,
            conflictCoordinator: nil, approvals: approvals,
            emit: { _, _ in }, cancelRun: {}, shellReport: { _ in })
        return (tools, approvals)
    }

    private func scope(
        unattended: Bool = false, sandboxes: HostExecPolicy.AgentSandboxes = allSandboxes
    ) -> HostExecRunScope {
        HostExecRunScope(worktree: NSTemporaryDirectory(), unattended: unattended, sandboxes: sandboxes)
    }

    private let goodReason = "uses Darwin libproc, which only exists on macOS"
    private let goodHostState = "the running Nucleic app's open file descriptors on this Mac"

    private func deniedMessage(_ reply: MCPApprovalServer.HostExecReply) -> String? {
        if case .denied(let message) = reply { return message }
        return nil
    }

    /// Waits for the gate to raise its card.
    private func pendingCard(_ approvals: ApprovalCoordinator) async throws -> ApprovalRequest {
        for _ in 0..<500 {
            if let request = await approvals.outstandingRequests().first { return request }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CancellationError()
    }

    // MARK: - Refused, whatever the language, even in Auto

    @Test func theTranscriptsSwiftProbeIsRefusedInAuto() async throws {
        let (tools, approvals) = makeTools()
        await tools.beginRun(sessionID: SessionID(rawValue: "s"), autoApprove: true)
        let reply = await tools.handleHostExecCall(
            .init(command: "swift probe.swift", reason: goodReason),
            workdir: NSTemporaryDirectory(), scope: scope())
        let message = try #require(deniedMessage(reply))
        #expect(message.contains("runs code you wrote"))
        #expect(message.contains("probe.swift"))
        #expect(message.contains("mac_vm_exec"))
        #expect(message.contains("linux_container"))
        #expect(message.contains("host_state"))
        #expect(message.hasSuffix(HostExecPolicy.refusalScope))
        #expect(await approvals.outstandingRequests().isEmpty)
    }

    @Test func anyLanguageGetsTheSameRefusal() async throws {
        for command in [
            "python3 probe.py", "node probe.js", "bash probe.sh", "osascript -e 'beep'",
            "swiftc p.swift -o p && ./p", "xcrun swift probe.swift", "find . -exec ./p {} \\;",
            "perl -e 'print 1'", "cc p.c && ./a.out",
        ] {
            let (tools, _) = makeTools()
            await tools.beginRun(sessionID: SessionID(rawValue: "s"), autoApprove: true)
            let reply = await tools.handleHostExecCall(
                .init(command: command, reason: goodReason), workdir: NSTemporaryDirectory(), scope: scope())
            #expect(deniedMessage(reply)?.contains("runs code you wrote") == true, "\(command)")
        }
    }

    @Test func aProjectScriptInAContainerLanguageKeepsTheContainerRefusal() async throws {
        let (tools, _) = makeTools(agentsCode: false)
        let reply = await tools.handleHostExecCall(
            .init(command: "python3 tools/gen.py", reason: goodReason),
            workdir: NSTemporaryDirectory(), scope: scope())
        let message = try #require(deniedMessage(reply))
        #expect(message.contains("runs inside the sandbox container"))
        #expect(message.hasSuffix(HostExecPolicy.refusalScope))
    }

    @Test func aVagueHostStateIsRefusedAndSaysSo() async throws {
        let (tools, _) = makeTools()
        let reply = await tools.handleHostExecCall(
            .init(command: "swift probe.swift", reason: goodReason, hostState: "needed"),
            workdir: NSTemporaryDirectory(), scope: scope())
        #expect(deniedMessage(reply)?.contains("too vague") == true)
    }

    @Test func withNoSandboxTheAgentIsToldToStopAndAsk() async throws {
        let (tools, _) = makeTools()
        let none = HostExecPolicy.AgentSandboxes(
            runsInContainer: false, scratchContainers: false, linuxVM: false, macVM: false)
        let reply = await tools.handleHostExecCall(
            .init(command: "swift probe.swift", reason: goodReason),
            workdir: NSTemporaryDirectory(), scope: scope(sandboxes: none))
        let message = try #require(deniedMessage(reply))
        #expect(message.contains("no sandbox of its own"))
        #expect(!message.contains("mac_vm_exec"))
    }

    // MARK: - With host_state: a person decides, every time

    @Test func aStatedHostNeedRaisesACardThatAutoNeverAnswers() async throws {
        let (tools, approvals) = makeTools()
        await tools.beginRun(sessionID: SessionID(rawValue: "s"), autoApprove: true)
        let gate = Task {
            await tools.handleHostExecCall(
                .init(command: "swift probe.swift", reason: goodReason, hostState: goodHostState),
                workdir: NSTemporaryDirectory(), scope: scope())
        }
        let card = try await pendingCard(approvals)
        #expect(card.title.hasPrefix("Run code the agent wrote on host"))
        #expect(card.input[HostExecPolicy.hostStateInputKey]?.stringValue == goodHostState)
        #expect(HostExecPolicy.isAgentCodeRequest(toolName: card.toolName, input: card.input))
        #expect(card.forbidsRememberedAllow)
        await approvals.resolve(card.id, .deny(reason: "not now"), by: "user")
        let message = try #require(deniedMessage(await gate.value))
        #expect(message.contains("did not approve"))
        #expect(message.contains("not now"))
        #expect(message.hasSuffix(HostExecPolicy.refusalScope))
    }

    @Test func allowForSessionNeverCoversAgentCode() async throws {
        let (tools, approvals) = makeTools()
        // Earn a session grant on an ordinary host-only command (it has no agent code to judge).
        let first = Task {
            await tools.handleHostExecCall(
                .init(command: "xcrun --find swift", reason: "locates the Xcode toolchain on the Mac"),
                workdir: NSTemporaryDirectory(), scope: scope())
        }
        let grantCard = try await pendingCard(approvals)
        #expect(!grantCard.forbidsRememberedAllow)
        await approvals.resolve(grantCard.id, .allowAlways(.session), by: "user")
        guard case .ran = await first.value else {
            Issue.record("the granted host-only command should have run")
            return
        }

        // The grant now covers host-only commands: the next one runs without a card.
        guard case .ran = await tools.handleHostExecCall(
            .init(command: "xcrun --find swift", reason: "locates the Xcode toolchain on the Mac"),
            workdir: NSTemporaryDirectory(), scope: scope())
        else {
            Issue.record("the session grant should cover a host-only command")
            return
        }

        // Agent code with a stated need still raises its own card.
        let probe = Task {
            await tools.handleHostExecCall(
                .init(command: "swift probe.swift", reason: goodReason, hostState: goodHostState),
                workdir: NSTemporaryDirectory(), scope: scope())
        }
        let card = try await pendingCard(approvals)
        #expect(card.forbidsRememberedAllow)
        await approvals.resolve(card.id, .deny(reason: nil), by: "user")
        #expect(deniedMessage(await probe.value)?.contains("did not approve") == true)
    }

    @Test func theUnattendedCardIsDeniedAfterTheTimeout() async throws {
        let (tools, approvals) = makeTools(timeout: .milliseconds(100))
        let reply = await tools.handleHostExecCall(
            .init(command: "swift probe.swift", reason: goodReason, hostState: goodHostState),
            workdir: NSTemporaryDirectory(), scope: scope(unattended: true))
        let message = try #require(deniedMessage(reply))
        #expect(message.contains("No one approved"))
        #expect(message.contains("mac_vm_exec"))
        #expect(await approvals.outstandingRequests().isEmpty)
    }

    // MARK: - The policy's own answers

    @Test func agentCodeIsNeverAutoApproved() {
        #expect(!HostExecPolicy.autoApproves(.agentCode, chatIsAuto: true))
        #expect(HostExecPolicy.autoApproves(.hostOnly, chatIsAuto: true))
    }

    @Test func onlyAnAgentCodeCardForbidsARememberedAllow() {
        let tool = MCPApprovalServer.qualifiedHostExecToolName
        let plain = JSONValue.object(["command": .string("swift build"), "reason": .string("x")])
        let agent = JSONValue.object([
            "command": .string("swift probe.swift"), "reason": .string("x"),
            HostExecPolicy.agentCodeInputKey: .array([.string("probe.swift")]),
        ])
        #expect(!ApprovalCoordinator.forbidsRememberedAllow(toolName: tool, input: plain))
        #expect(ApprovalCoordinator.forbidsRememberedAllow(toolName: tool, input: agent))
    }

    /// The repo's git/gh shim hook ends its refusals with the same sentence as the app's gate.
    @Test func theShimHookSaysTheSameRefusalScope() throws {
        let hook = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".claude/hooks/block-host-shims.mjs")
        let source = try String(contentsOf: hook, encoding: .utf8)
        let start = try #require(source.range(of: "const REFUSAL_SCOPE ="))
        let end = try #require(source.range(of: ";", range: start.upperBound..<source.endIndex))
        let literal = source[start.upperBound..<end.lowerBound]
            .replacingOccurrences(of: #""\s*\+\s*""#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        #expect(literal == HostExecPolicy.refusalScope)
    }
}
