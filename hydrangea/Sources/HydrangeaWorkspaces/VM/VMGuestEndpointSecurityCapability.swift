import Foundation
import HydrangeaProtocol

/// Whether a macOS guest's Endpoint Security client is delivering events
/// (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §6). The guest agent reports one of these in the `es`
/// object of its `ping` reply and of every `es-events` reply; the raw values are the wire spellings
/// (hydrangea/fixtures/vm-guest-es/v1). A state this build does not know rides as the open
/// `unknown` case and is treated as not delivering.
public enum VMGuestEndpointSecurityState: String, Sendable, Hashable, CaseIterable {
    /// The client is subscribed and delivering.
    case active
    /// No system extension is installed in the guest.
    case notInstalled
    /// The system extension is waiting for the user or the device-management profile to approve it.
    case awaitingApproval
    /// Endpoint Security refused the client for a missing entitlement (`NOT_ENTITLED`).
    case notEntitled
    /// Endpoint Security refused the client for a missing privacy grant (`NOT_PERMITTED`).
    case notPermitted
    /// The client started and then stopped, or could not start for another reason.
    case failed
    /// The guest agent reports no Endpoint Security support at all (a wire v3 agent).
    case absent
}

/// The `es` status object, with the agent wire version it was read beside.
public struct VMGuestEndpointSecurityStatus: Sendable, Equatable {
    public let state: HydrangeaTraceOpen<VMGuestEndpointSecurityState>
    /// The reporting extension's identifier, compared by the capability against host data.
    public let extensionID: String?
    public let extensionVersion: String?
    /// The agent's `ping` `version`; 0 when the reply carried none.
    public let agentWireVersion: Int
    /// A short guest-supplied explanation for a state that is not `active`.
    public let reason: String?

    public init(
        state: HydrangeaTraceOpen<VMGuestEndpointSecurityState>, extensionID: String? = nil,
        extensionVersion: String? = nil, agentWireVersion: Int, reason: String? = nil
    ) {
        self.state = state
        self.extensionID = extensionID
        self.extensionVersion = extensionVersion
        self.agentWireVersion = agentWireVersion
        self.reason = reason
    }

    /// The status carried by a `ping` reply: its `version` and its `es` object.
    public init(pingReply: JSONValue) {
        self.init(esObject: pingReply["es"], agentWireVersion: pingReply["version"]?.intValue ?? 0)
    }

    /// The status carried by an `es` object. A missing or non-object value is `.absent`, as is an
    /// object without a string `state`.
    public init(esObject: JSONValue?, agentWireVersion: Int) {
        guard let object = esObject?.objectValue, let state = object["state"]?.stringValue else {
            self.init(state: .known(.absent), agentWireVersion: agentWireVersion)
            return
        }
        self.init(
            state: HydrangeaTraceOpen(rawValue: state),
            extensionID: object["extensionID"]?.stringValue,
            extensionVersion: object["extensionVersion"]?.stringValue,
            agentWireVersion: agentWireVersion,
            reason: object["reason"]?.stringValue)
    }

    /// The `es` object for this status: what the guest agent writes and the corpus pins.
    public var esObject: JSONValue {
        var object: [String: JSONValue] = ["state": .string(state.rawValue)]
        if let extensionID { object["extensionID"] = .string(extensionID) }
        if let extensionVersion { object["extensionVersion"] = .string(extensionVersion) }
        if let reason { object["reason"] = .string(reason) }
        return .object(object)
    }
}

/// Decides, from an agent's reported status, which trace facets a macOS guest can honestly claim.
///
/// Facets turn on only when all four hold: the agent's wire version reaches the minimum, the state
/// is `active`, the reporting extension is the one the host expects, and the event drain is healthy.
/// Anything else is shell only, with a gate text (`es:<state>`) that names the reason. `network`,
/// `dns` and `credentialReads` are never claimed for a macOS guest.
public struct VMGuestEndpointSecurityCapability: Sendable, Equatable {
    /// The first agent wire version that carries `es` and the `es-events` op.
    public static let defaultMinimumAgentWireVersion = 4

    /// The identifier the host expects the guest's extension to report. Host data: the embedding
    /// app supplies it, so the SDK carries no literal.
    public let expectedExtensionID: String
    public let minimumAgentWireVersion: Int

    public init(
        expectedExtensionID: String,
        minimumAgentWireVersion: Int = VMGuestEndpointSecurityCapability.defaultMinimumAgentWireVersion
    ) {
        self.expectedExtensionID = expectedExtensionID
        self.minimumAgentWireVersion = minimumAgentWireVersion
    }

    /// The verdict for one status.
    public struct Evaluation: Sendable, Equatable {
        /// Whether the Endpoint Security facets (`processExec`, `fileWrites`) are on.
        public let facetsOn: Bool
        public let coverage: HydrangeaTraceCoverage
        /// `es:active`, `es:notInstalled`, …, `es:mismatch` or `es:unknown`; the environment's gate text.
        public let gate: String

        public init(facetsOn: Bool, coverage: HydrangeaTraceCoverage, gate: String) {
            self.facetsOn = facetsOn
            self.coverage = coverage
            self.gate = gate
        }
    }

    /// - Parameters:
    ///   - status: nil when there is no source or the agent was unreachable (shell only, `es:absent`).
    ///   - hasShell: false for an image without the shell, which drops `shellCommands`.
    ///   - drainHealthy: false once an `es-events` poll has failed; facets go off with `es:failed`.
    public func evaluate(
        _ status: VMGuestEndpointSecurityStatus?, hasShell: Bool = true, drainHealthy: Bool = true
    ) -> Evaluation {
        func off(_ gate: String) -> Evaluation {
            Evaluation(
                facetsOn: false, coverage: hasShell ? .macGuestShell : HydrangeaTraceCoverage.none, gate: gate)
        }
        guard let status else { return off(Self.gate(.absent)) }
        if status.agentWireVersion < minimumAgentWireVersion { return off(Self.gate(.absent)) }
        switch status.state {
        case .unknown: return off("es:unknown")
        case .known(let state):
            guard state == .active else { return off(Self.gate(state)) }
        }
        guard status.extensionID == expectedExtensionID else { return off("es:mismatch") }
        guard drainHealthy else { return off(Self.gate(.failed)) }
        let facets: Set<HydrangeaTraceCoverage.Facet> =
            hasShell ? [.shellCommands, .processExec, .fileWrites] : [.processExec, .fileWrites]
        return Evaluation(
            facetsOn: true,
            coverage: hasShell ? .macGuestEndpointSecurity : HydrangeaTraceCoverage(facets),
            gate: Self.gate(.active))
    }

    static func gate(_ state: VMGuestEndpointSecurityState) -> String { "es:\(state.rawValue)" }
}
