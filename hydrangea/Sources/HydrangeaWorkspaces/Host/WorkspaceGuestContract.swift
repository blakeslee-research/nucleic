import Foundation

/// The guest-side ABI of a host's images: where relayed host sockets appear inside the guest, the
/// loopback ports the in-guest bridge exposes for them, and the VM agent's vsock port (C1 plan §1.8).
/// These bytes are baked into published images, so they are host-supplied values rather than SDK
/// literals; the app's value equals today's bytes. A future image may ship a neutral contract, and
/// the host then selects the contract per image.
public struct WorkspaceGuestContract: Sendable, Equatable {
    /// One host socket relayed into the guest and bridged to a loopback port there.
    public struct RelayedSocket: Sendable, Equatable {
        /// The host's key for the socket ("control", "proxy").
        public let name: String
        /// Where the relayed socket appears inside the guest.
        public let guestPath: String
        /// The in-guest loopback port the bridge forwards to ``guestPath``.
        public let bridgePort: UInt16
        /// Environment the bridge reads at start to open this socket's forwarder, in the image's
        /// own names; empty for a socket the bridge opens unprompted (the control socket). Engines
        /// render it sorted by key, so the bytes the guest sees are stable.
        public let bridgeEnv: [String: String]

        public init(
            name: String, guestPath: String, bridgePort: UInt16, bridgeEnv: [String: String] = [:]
        ) {
            self.name = name
            self.guestPath = guestPath
            self.bridgePort = bridgePort
            self.bridgeEnv = bridgeEnv
        }

        /// ``bridgeEnv`` as `KEY=value ` assignments, sorted by key, each followed by a space, ready
        /// to prefix a shell command.
        public var bridgeEnvPrefix: String {
            bridgeEnv.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value) " }.joined()
        }
    }

    /// The well-known key of the control socket every session container relays (tool endpoint and
    /// interceptors). The control plane is mandatory for session containers.
    public static let controlSocketName = "control"
    /// The well-known key of the optional second socket a host relays beside the control socket
    /// (a credential proxy for the agent's model traffic).
    public static let proxySocketName = "proxy"

    public var relayedSockets: [RelayedSocket]
    /// Where the in-guest bridge program lives.
    public var controlBridgeGuestPath: String
    /// Environment the bridge reads at start (per relayed socket, in the image's own names).
    public var bridgeEnv: [String: String]
    /// The VM guest agent's vsock port.
    public var vmAgentPort: UInt32

    public init(
        relayedSockets: [RelayedSocket], controlBridgeGuestPath: String,
        bridgeEnv: [String: String] = [:], vmAgentPort: UInt32
    ) {
        self.relayedSockets = relayedSockets
        self.controlBridgeGuestPath = controlBridgeGuestPath
        self.bridgeEnv = bridgeEnv
        self.vmAgentPort = vmAgentPort
    }

    /// The relayed socket with `name`, if the contract has one.
    public func socket(named name: String) -> RelayedSocket? {
        relayedSockets.first { $0.name == name }
    }

    /// The control socket; `nil` only for a contract with no control plane (agent scratch boxes).
    public var control: RelayedSocket? { socket(named: Self.controlSocketName) }

    /// The proxy socket, when the contract has one.
    public var proxy: RelayedSocket? { socket(named: Self.proxySocketName) }
}
