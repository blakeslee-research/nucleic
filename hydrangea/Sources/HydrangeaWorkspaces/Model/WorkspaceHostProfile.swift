import Foundation
import HydrangeaProtocol

/// Whether a workspace engine can put its workspaces under the hydrangeaOS kernel gate.
public enum WorkspaceGateAvailability: Sendable, Equatable {
    /// The engine has a gate transport (a gated guest kernel, or the host kernel on rung 2).
    case available
    /// The engine could gate, but cannot right now; the reason is actionable ("stock kernel").
    case unavailable(String)
    /// The class has no kernel control at all (`.host`, a macOS guest before C4).
    case notApplicable
}

/// What this host's engines can serve. Built by the host from its engines' `probe()`s; the host
/// turns it into the wire `EnvironmentProfile` for presence, so C1 changes no wire (C1 plan §1.3).
public struct WorkspaceHostProfile: Sendable, Equatable {
    /// One class an engine can serve here, and how full it is.
    public struct ClassOffer: Sendable, Equatable {
        public let workspaceClass: WorkspaceClass
        public let engine: WorkspaceEngineKind
        /// Architectures the engine runs natively ("arm64", "x86_64").
        public let nativeArchitectures: [String]
        public let emulatedArchitectures: [String]
        /// `nil` = unbounded by policy.
        public let capacity: Int?
        public let inUse: Int
        /// The trace facets this engine can deliver (C3 §6).
        public let coverage: HydrangeaTraceCoverage
        public let kernelGate: WorkspaceGateAvailability

        public init(
            workspaceClass: WorkspaceClass, engine: WorkspaceEngineKind,
            nativeArchitectures: [String], emulatedArchitectures: [String] = [],
            capacity: Int?, inUse: Int, coverage: HydrangeaTraceCoverage,
            kernelGate: WorkspaceGateAvailability
        ) {
            self.workspaceClass = workspaceClass
            self.engine = engine
            self.nativeArchitectures = nativeArchitectures
            self.emulatedArchitectures = emulatedArchitectures
            self.capacity = capacity.map { max(0, $0) }
            self.inUse = max(0, inUse)
            self.coverage = coverage
            self.kernelGate = kernelGate
        }

        /// Free slots, or `nil` when unbounded.
        public var freeSlots: Int? { capacity.map { max(0, $0 - inUse) } }
    }

    public let offers: [ClassOffer]
    /// Classes this host cannot serve, each with an actionable reason ("requires Apple silicon",
    /// "no /dev/kvm: enable nested virtualization on this instance, or install hydrangeaOS").
    public let unavailable: [WorkspaceClass: String]

    public init(offers: [ClassOffer], unavailable: [WorkspaceClass: String] = [:]) {
        self.offers = offers
        self.unavailable = unavailable
    }

    /// The first offer for `workspaceClass`, if any engine serves it.
    public func offer(for workspaceClass: WorkspaceClass) -> ClassOffer? {
        offers.first { $0.workspaceClass == workspaceClass }
    }

    /// Profiles from several engines, merged. Offers keep the engines' order; an `unavailable`
    /// reason is dropped for a class some engine does offer.
    public static func merging(_ profiles: [WorkspaceHostProfile]) -> WorkspaceHostProfile {
        let offers = profiles.flatMap(\.offers)
        let offered = Set(offers.map(\.workspaceClass))
        var unavailable: [WorkspaceClass: String] = [:]
        for profile in profiles {
            for (workspaceClass, reason) in profile.unavailable
            where !offered.contains(workspaceClass) && unavailable[workspaceClass] == nil {
                unavailable[workspaceClass] = reason
            }
        }
        return WorkspaceHostProfile(offers: offers, unavailable: unavailable)
    }
}
