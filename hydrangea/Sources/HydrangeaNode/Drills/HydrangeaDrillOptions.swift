import Foundation
import HydrangeaProtocol

public extension HydrangeaNode {
    /// The host's opt-in to drills (docs/AGENT_EVACUATION.md R19, invariant I6). It lives on
    /// `Configuration.drills`, which is nil by default, and a nil option leaves the node with no
    /// drill controller at all: no simulated conditions, no fault points, no control endpoint.
    /// Nucleic sets it only in `dev`-channel builds.
    struct DrillOptions: Codable, Sendable, Equatable {
        /// I4's default hard expiry: ten minutes.
        public static let standardExpirySeconds: Double = 600

        /// The expiry of a drill started without one of its own, in wall-clock seconds.
        public var defaultExpirySeconds: Double
        /// Where the local control endpoint listens (R19.5): a 0600 Unix socket, or an
        /// owner-only named pipe on Windows. The host chooses it; nil serves no endpoint.
        public var controlEndpointPath: String?

        public init(
            defaultExpirySeconds: Double = Self.standardExpirySeconds,
            controlEndpointPath: String? = nil
        ) {
            self.defaultExpirySeconds = defaultExpirySeconds
            self.controlEndpointPath = controlEndpointPath
        }
    }
}
