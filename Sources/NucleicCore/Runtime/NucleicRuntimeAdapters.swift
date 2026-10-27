import Foundation
import HydrangeaCore
// os.Logger on Darwin; the stderr shim (HydrangeaCore's PortableLogging) elsewhere.
#if canImport(os)
import os
#endif

// Nucleic's implementations of the SDK runtime-host ports (hydrangea/docs/HYDRANGEA_RUNTIME_PORT.md
// §3, checklist step 6), one concern per file in this directory:
//
//   approvals          this file                      ApprovalCoordinator, NucleicApprovalPolicyAdapter
//   credentials        NucleicCredentialPort          the Claude broker and the host Codex login
//   workspace exec     NucleicWorkspaceExec           ProcessHost, ContainerManager, ContainerControlPlane
//   tool endpoint      NucleicToolEndpoint            ApprovalServerRegistry, MCPApprovalServer
//   supervision        NucleicProcessSupervision      ProcessStallMonitor and the handle escalation
//   edit gate          ConflictCoordinator            conforms in ConflictCoordinator.swift
//   log sink           this file                      NucleicLogSink over the app's Logger categories
//
// `NucleicRuntimeHost` (NucleicRuntimeHost.swift) composes them, and `AppStore` holds one. Nothing
// passes it to the backends yet: they keep their direct calls until A2 swaps them over one concern at
// a time.

/// The coordinator already has the broker's exact shape; its `ResolveOutcome` is the SDK type.
extension ApprovalCoordinator: HydrangeaApprovalBroker {}

/// Nucleic's approval policy behind the SDK port: risk from the SDK's `GenericRiskClassifier`
/// composed with Nucleic's host-tool table (`RiskClassifier.hostToolRisks`), explicit-decision
/// calls from `NucleicApprovalPolicy`. The port's `shouldAutoApprove` then agrees with
/// `NucleicApprovalPolicy.shouldAutoApprove` call for call.
public struct NucleicApprovalPolicyAdapter: HydrangeaApprovalPolicy {
    /// The host tools' risks this policy adds to the generic classifier.
    public let toolRisks: ToolRiskTable

    public init(toolRisks: ToolRiskTable = RiskClassifier.hostToolRisks) {
        self.toolRisks = toolRisks
    }

    /// The policy a backend consults: its threaded host's when it has one, else Nucleic's own, so
    /// a backend built without a host classifies exactly as before.
    public static func resolved(_ host: (any HydrangeaRuntimeHost)?) -> any HydrangeaApprovalPolicy {
        host?.approvalPolicy ?? NucleicApprovalPolicyAdapter()
    }

    public func risk(toolName: String, input: JSONValue) -> Risk {
        GenericRiskClassifier.classify(toolName: toolName, input: input, table: toolRisks)
    }

    public func requiresExplicitUserDecision(toolName: String, input: JSONValue) -> Bool {
        NucleicApprovalPolicy.requiresExplicitUserDecision(toolName: toolName, input: input)
    }

    /// The shared tools' text, else the Obsidian text, else the tool's name
    /// (``RiskClassifier/title(toolName:input:)``).
    public func title(toolName: String, input: JSONValue) -> String {
        RiskClassifier.title(toolName: toolName, input: input)
    }

    public func detail(toolName: String, input: JSONValue) -> String {
        RiskClassifier.detail(toolName: toolName, input: input)
    }
}

/// The per-session approval brokers behind `HydrangeaRuntimeHost.approvals(for:)`: one fresh
/// ``ApprovalCoordinator`` per session, created on first use, which is today's one coordinator per
/// backend instance. A session's broker lives until `discard`, so the second `approvals(for:)` for a
/// session reaches the same waiters the first one parked.
public final class NucleicApprovalBrokers: @unchecked Sendable {
    private let lock = NSLock()
    private var bySession: [SessionID: ApprovalCoordinator] = [:]
    private let make: @Sendable () -> ApprovalCoordinator

    public init(make: @escaping @Sendable () -> ApprovalCoordinator = { ApprovalCoordinator() }) {
        self.make = make
    }

    public func broker(for session: SessionID) -> ApprovalCoordinator {
        lock.withLock {
            if let existing = bySession[session] { return existing }
            let coordinator = make()
            bySession[session] = coordinator
            return coordinator
        }
    }

    /// The session ended: drop its broker. Anything still parked on it should have been settled
    /// with `cancelOutstanding` first.
    public func discard(_ session: SessionID) {
        _ = lock.withLock { bySession.removeValue(forKey: session) }
    }

    /// Sessions that currently have a broker.
    public var sessionCount: Int { lock.withLock { bySession.count } }
}

/// The SDK's log sink over one of the app's `Logger` categories. Every line is recorded public,
/// which is what the call sites it replaces did: their only interpolations were error
/// descriptions and byte counts, each already marked `privacy: .public`.
public struct NucleicLogSink: HydrangeaLogSink {
    private let logger: Logger

    init(_ logger: Logger) { self.logger = logger }

    /// Claude subscription auth and token-proxy tracing (category "claudeauth").
    public static let claudeAuth = NucleicLogSink(claudeAuthLog)

    public func log(_ level: HydrangeaLogLevel, _ message: String) {
        switch level {
        case .debug: logger.debug("\(message, privacy: .public)")
        case .info: logger.info("\(message, privacy: .public)")
        case .notice: logger.notice("\(message, privacy: .public)")
        case .error: logger.error("\(message, privacy: .public)")
        }
    }

    // MARK: Diagnostic routing (A3)

    /// A typed health event, routed straight to the persistent ``ProxyHealthLog``. This is a
    /// separate route from ``log(_:_:)``: prose is never parsed back into an event, and the event
    /// carries only the log's typed, redacted fields. Never blocks; a failing log drops the event.
    public func diagnostic(_ event: ProxyHealthEvent, to log: ProxyHealthLog = .shared) {
        log.record(event)
    }

    /// A line a sandbox bridge wrote for its health probe (``ProxyHealthBridgeLine``), routed for
    /// `container`. Returns false, recording nothing, for a line that is not a valid bridge line.
    @discardableResult
    public func diagnosticBridgeLine(
        _ line: String, container: String, to log: ProxyHealthLog = .shared
    ) -> Bool {
        guard let event = ProxyHealthBridgeLine.parse(line, container: container) else { return false }
        log.record(event)
        return true
    }
}
