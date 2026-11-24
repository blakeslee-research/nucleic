import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import Testing

@testable import HydrangeaVault
@testable import HydrangeaVaultTools

// The approval adapter (credential vault plan §6.2.4 B9): the broker's per-use approval port, built over the approval
// broker's call that waits for a person. What these prove: it waits even when the approval broker holds a remembered allow
// for the same tool and auto mode is on (it consults neither), it returns the person's decision unchanged, and, through a
// real `VaultBroker` and the fake executor, that an allow fills, a deny and a timeout refuse `approvalDenied`, "allow
// always" counts as one allow (the next fill asks again) and an edited input is ignored.
//
// Every wait is a bounded condition (`eventually`); nothing sleeps for a fixed time to let something happen.

/// An approval broker that records what is asked of it: how often a remembered decision was looked up, who answered what.
/// It can hold a remembered allow for every tool, the thing the adapter must never use.
actor SpyApprovalBroker: HydrangeaApprovalBroker {
    private var pending: [ApprovalID: CheckedContinuation<ApprovalResolved, Never>] = [:]
    private var requests: [ApprovalID: ApprovalRequest] = [:]
    private var answered: Set<ApprovalID> = []
    private let remembersAllows: Bool
    private(set) var cachedLookups = 0
    private(set) var responders: [String] = []

    init(remembersAllows: Bool = false) { self.remembersAllows = remembersAllows }

    func cachedDecision(toolName: String, input: JSONValue) -> ApprovalResolved? {
        cachedLookups += 1
        guard remembersAllows else { return nil }
        return ApprovalResolved(id: .generate(), decision: .allow(), decidedBy: "always-rule", decidedAt: Date())
    }

    func waitForDecision(_ request: ApprovalRequest) async -> ApprovalResolved {
        await withCheckedContinuation { continuation in
            pending[request.id] = continuation
            requests[request.id] = request
        }
    }

    func resolve(_ id: ApprovalID, _ decision: Decision, by responder: String) -> ApprovalResolveOutcome {
        if answered.contains(id) { return .alreadyResolved }
        guard let continuation = pending.removeValue(forKey: id) else { return .unknownID }
        requests.removeValue(forKey: id)
        answered.insert(id)
        responders.append(responder)
        continuation.resume(
            returning: ApprovalResolved(id: id, decision: decision, decidedBy: responder, decidedAt: Date()))
        return .resolved
    }

    func cancelOutstanding(reason: String) {
        for (id, continuation) in pending {
            answered.insert(id)
            continuation.resume(
                returning: ApprovalResolved(
                    id: id, decision: .deny(reason: reason), decidedBy: "system", decidedAt: Date()))
        }
        pending.removeAll()
        requests.removeAll()
    }

    func outstandingRequests() -> [ApprovalRequest] {
        requests.values.sorted { ($0.createdAt, $0.id.rawValue) < ($1.createdAt, $1.id.rawValue) }
    }
}

/// A policy under which auto mode would answer everything.
struct AutoModePolicy: HydrangeaApprovalPolicy {
    func risk(toolName: String, input: JSONValue) -> Risk { .network }
    func requiresExplicitUserDecision(toolName: String, input: JSONValue) -> Bool { false }
}

@Suite("Vault approval adapter")
struct VaultApprovalAdapterTests {
    static let session = SessionID(rawValue: "tool-session-1")

    static func request(_ input: JSONValue = ["workspaceID": "workspace-fake"]) -> ApprovalRequest {
        ApprovalRequest(
            id: .generate(), sessionID: session, toolCallID: nil, toolName: VaultBroker.approvalToolName,
            input: input, title: "Fill a login", risk: .network, createdAt: Date())
    }

    /// True as soon as `condition` holds, false after `timeout` (never a fixed sleep).
    static func eventually(
        timeout: Duration = .seconds(10), _ condition: @Sendable () async -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    static func outstanding(_ broker: SpyApprovalBroker, _ count: Int) async -> Bool {
        await eventually { await broker.outstandingRequests().count == count }
    }

    /// Starts the real fill tool for `handle` and returns its task.
    static func startFill(_ rig: ToolsRig, handle: String) throws -> Task<HostToolResult, Never> {
        let tool = try #require(rig.tool(VaultHostTools.fillName))
        let call = HostToolCall(
            arguments: [
                "handle": .string(handle), "target": VaultHostToolsTests.target(), "submit": false,
            ],
            context: rig.context())
        return Task { await tool.handler(call) }
    }

    /// One fill through a fresh per-use rig whose port is the adapter over `broker`; the person answers with `decision`
    /// once the request is outstanding. Returns the fill's output and the rig.
    static func fill(
        answering decision: Decision, over broker: SpyApprovalBroker
    ) async throws -> (ToolOutput, ToolsRig) {
        let rig = try await ToolsRig(mode: .perUse, approvals: VaultApprovalAdapter.port(over: broker))
        let handle = try #require(await rig.handle())
        let task = try startFill(rig, handle: handle)
        #expect(await outstanding(broker, 1), "the fill never asked")
        let asked = try #require(await broker.outstandingRequests().first)
        #expect(await broker.resolve(asked.id, decision, by: "person") == .resolved)
        let output = try #require(ToolOutput(await task.value))
        return (output, rig)
    }

    // MARK: Waiting for a person

    @Test("with a remembered allow for the tool and auto mode on, the adapter still waits for a person")
    func waitsDespiteRememberedAllowAndAutoMode() async throws {
        let broker = SpyApprovalBroker(remembersAllows: true)
        // The two shortcuts exist: a remembered allow answers this very tool, and auto mode would approve it.
        let probe = Self.request()
        #expect(await broker.cachedDecision(toolName: probe.toolName, input: probe.input) != nil)
        #expect(AutoModePolicy().shouldAutoApprove(autoApprove: true, toolName: probe.toolName, input: probe.input))
        let lookupsBefore = await broker.cachedLookups

        let port = VaultApprovalAdapter.port(over: broker)
        let request = Self.request()
        let answer = ToolsRecorder<Decision>()
        let asking = Task { answer.append(await port(request)) }
        #expect(await Self.outstanding(broker, 1), "the adapter did not wait on the broker")
        // Given every chance to answer by itself, it has not: no decision, and no remembered decision was consulted.
        #expect(answer.values.isEmpty)
        #expect(await broker.cachedLookups == lookupsBefore)
        #expect(await broker.outstandingRequests().first?.id == request.id)

        #expect(await broker.resolve(request.id, .deny(reason: "no"), by: "person") == .resolved)
        #expect(await Self.eventually { answer.values.count == 1 })
        #expect(answer.values == [.deny(reason: "no")])
        await asking.value
        #expect(await broker.cachedLookups == lookupsBefore)
    }

    @Test("a person's decision is returned as it was given: allow, an edited allow, allow always, deny, cancel run")
    func decisionsPassThrough() async throws {
        let decisions: [Decision] = [
            .allow(), .allow(updatedInput: ["workspaceID": "elsewhere"]), .allowAlways(.toolName),
            .deny(reason: "no"), .deny(reason: nil), .cancelRun,
        ]
        for decision in decisions {
            let broker = SpyApprovalBroker()
            let port = VaultApprovalAdapter.port(over: broker)
            let request = Self.request()
            let answer = ToolsRecorder<Decision>()
            let asking = Task { answer.append(await port(request)) }
            #expect(await Self.outstanding(broker, 1))
            #expect(await broker.resolve(request.id, decision, by: "person") == .resolved)
            #expect(await Self.eventually { answer.values.count == 1 })
            #expect(answer.values == [decision])
            await asking.value
        }
    }

    @Test("a session ending answers the waiting request with the broker's deny")
    func sessionEndDenies() async throws {
        let broker = SpyApprovalBroker()
        let port = VaultApprovalAdapter.port(over: broker)
        let answer = ToolsRecorder<Decision>()
        let asking = Task { answer.append(await port(Self.request())) }
        #expect(await Self.outstanding(broker, 1))
        await broker.cancelOutstanding(reason: "session ended")
        #expect(await Self.eventually { answer.values.count == 1 })
        #expect(answer.values == [.deny(reason: "session ended")])
        await asking.value
    }

    @Test("with an emitter, the adapter announces the card and its answer, and only those")
    func announcesWhenAsked() async throws {
        let broker = SpyApprovalBroker()
        let tags = ToolsRecorder<String>()
        let port = VaultApprovalAdapter.port(over: broker, emit: { kind, _ in tags.append(kind.tag) })
        let request = Self.request()
        let answer = ToolsRecorder<Decision>()
        let asking = Task { answer.append(await port(request)) }
        #expect(await Self.outstanding(broker, 1))
        #expect(tags.values == ["approvalRequested"])
        #expect(await broker.resolve(request.id, .allow(), by: "person") == .resolved)
        #expect(await Self.eventually { answer.values.count == 1 })
        await asking.value
        #expect(tags.values == ["approvalRequested", "approvalResolved"])
    }

    // MARK: Through the broker

    @Test("allow: the fill goes ahead and the value reaches the executor's page")
    func allowFills() async throws {
        let broker = SpyApprovalBroker(remembersAllows: true)
        let (output, rig) = try await Self.fill(answering: .allow(), over: broker)
        #expect(output.outcome == "filled")
        #expect(await rig.fake.holds(Sentinels.password, in: .password))
        #expect(await broker.cachedLookups == 0)
    }

    @Test("deny: the fill is refused approvalDenied and nothing is entered")
    func denyRefuses() async throws {
        let broker = SpyApprovalBroker()
        let (output, rig) = try await Self.fill(answering: .deny(reason: "no"), over: broker)
        #expect(output.outcome == "refused")
        #expect(output.reason == "approvalDenied")
        #expect(await rig.fake.fieldsSetCount() == 0)
    }

    @Test("cancel run is a refusal too")
    func cancelRunRefuses() async throws {
        let broker = SpyApprovalBroker()
        let (output, rig) = try await Self.fill(answering: .cancelRun, over: broker)
        #expect(output.reason == "approvalDenied")
        #expect(await rig.fake.fieldsSetCount() == 0)
    }

    @Test("allow always from this path is one allow: the next fill asks again")
    func allowAlwaysIsOneAllow() async throws {
        let broker = SpyApprovalBroker()
        let rig = try await ToolsRig(mode: .perUse, approvals: VaultApprovalAdapter.port(over: broker))
        let handle = try #require(await rig.handle())
        for round in 1...2 {
            let task = try Self.startFill(rig, handle: handle)
            #expect(await Self.outstanding(broker, 1), "round \(round): the fill did not ask")
            let asked = try #require(await broker.outstandingRequests().first)
            #expect(await broker.resolve(asked.id, .allowAlways(.toolName), by: "person") == .resolved)
            let output = try #require(ToolOutput(await task.value))
            #expect(output.outcome == "filled", "round \(round)")
        }
        #expect(await broker.cachedLookups == 0)
    }

    @Test("an edited input is ignored: the fill goes where the agent asked, with what it asked")
    func editedInputIsIgnored() async throws {
        let broker = SpyApprovalBroker()
        let edited: JSONValue = ["workspaceID": "workspace-of-someone-else", "fields": ["totp"]]
        let (output, rig) = try await Self.fill(answering: .allow(updatedInput: edited), over: broker)
        #expect(output.outcome == "filled")
        #expect(output.filled == ["password"])
        #expect(await rig.fake.holds(Sentinels.password, in: .password))
        #expect(rig.audits.values.count > 0)
    }

    @Test("no answer within the broker's timeout: approvalDenied, and the request is dismissed")
    func timeoutRefusesAndDismisses() async throws {
        let broker = SpyApprovalBroker()
        let rig = try await ToolsRig(mode: .perUse, approvals: VaultApprovalAdapter.port(over: broker))
        await rig.broker.setApprovalTimeout(.milliseconds(200))
        let handle = try #require(await rig.handle())
        let output = try #require(ToolOutput(await rig.call(
            VaultHostTools.fillName,
            ["handle": .string(handle), "target": VaultHostToolsTests.target(), "submit": false])))
        #expect(output.outcome == "refused")
        #expect(output.reason == "approvalDenied")
        #expect(await rig.fake.fieldsSetCount() == 0)
        // The card does not stay open after the broker gave up on it.
        #expect(await Self.outstanding(broker, 0), "the request stayed outstanding")
        #expect(await Self.eventually { await broker.responders == [VaultApprovalAdapter.dismissedBy] })
    }
}
