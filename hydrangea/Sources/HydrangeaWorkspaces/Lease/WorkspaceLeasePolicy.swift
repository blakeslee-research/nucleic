import Foundation
import HydrangeaProtocol

// The two per-class consents of cross-host workspace leases and the two halves of the portable spec
// they gate (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §3.3, §8.20). Pure values and pure
// functions: the embedding host keeps the settings, these decide what they mean.
//
// - The grantor serves a class or it does not (`WorkspaceLeaseServePolicy`); a lease for a class it
//   does not serve is refused `servingDisabled`, however the offer got there.
// - The borrower may take a class from another device or may not (`WorkspaceLeaseBorrowPolicy`);
//   an offer is never built for a class it may not.
//
// Both default to off: nothing is lent and nothing is borrowed until a person turns it on.

/// What this host lends: the classes it serves and the most any one lease may take of it.
public struct WorkspaceLeaseServePolicy: Sendable, Equatable {
    /// The classes this host serves. `host` is never leasable and is ignored.
    public var classes: Set<WorkspaceClass>
    /// Ceilings on a lease's resources; a request above one is granted the ceiling. Nil: the
    /// host's own defaults decide.
    public var maxCPUs: Int?
    public var maxMemoryGiB: Int?
    public var maxDiskGiB: Int?

    public init(
        classes: Set<WorkspaceClass> = [], maxCPUs: Int? = nil, maxMemoryGiB: Int? = nil,
        maxDiskGiB: Int? = nil
    ) {
        self.classes = classes
        self.maxCPUs = maxCPUs.map { max(1, $0) }
        self.maxMemoryGiB = maxMemoryGiB.map { max(1, $0) }
        self.maxDiskGiB = maxDiskGiB.map { max(1, $0) }
    }

    /// Serves nothing: the default.
    public static let off = WorkspaceLeaseServePolicy()

    /// The classes actually lent: the opted-in ones a guest can be (never `host`).
    public var leasable: Set<WorkspaceClass> { classes.filter(\.isLeasable) }

    public func serves(_ workspaceClass: WorkspaceClass) -> Bool {
        workspaceClass.isLeasable && classes.contains(workspaceClass)
    }
}

/// What this host's sessions may take from other devices: the classes they may borrow.
public struct WorkspaceLeaseBorrowPolicy: Sendable, Equatable {
    public var classes: Set<WorkspaceClass>

    public init(classes: Set<WorkspaceClass> = []) { self.classes = classes }

    /// Borrows nothing: the default.
    public static let off = WorkspaceLeaseBorrowPolicy()

    public func allows(_ workspaceClass: WorkspaceClass) -> Bool {
        workspaceClass.isLeasable && classes.contains(workspaceClass)
    }
}

/// The names a leased workspace has on the device that lends it.
public enum WorkspaceLeaseNaming {
    /// The grantor's own name for a lease's guest. It is derived from the owning session and the
    /// borrower's logical name, so it is stable across an adoption (the new owner's lease finds the
    /// same warm guest), distinct from any workspace the grantor runs for itself, and a
    /// filesystem-safe token (a VM's name is its clone directory).
    public static func hostedName(session: SessionID, logicalName: String) -> String {
        let owner = token(session.rawValue, limit: 8)
        let name = token(logicalName, limit: 40)
        return "lease-\(owner)-\(name.isEmpty ? "workspace" : name)"
    }

    /// `[a-z0-9-]` only, no leading or trailing `-`, at most `limit` characters.
    static func token(_ raw: String, limit: Int) -> String {
        let mapped = raw.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : Character("-") }
        let trimmed = String(mapped).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return String(trimmed.prefix(limit)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// An architecture name in the one spelling leases compare (`arm64`, `x86_64`).
    public static func normalizedArchitecture(_ raw: String) -> String {
        switch raw.lowercased() {
        case "aarch64", "arm64", "arm64e": return "arm64"
        case "x86_64", "amd64", "x64": return "x86_64"
        case let other: return other
        }
    }
}

// MARK: - The borrower's half

/// Turns a session's own workspace spec into the portable offer its borrower sends, under the
/// borrow policy. No host path crosses: the worktree is named by session and project, the guest
/// mounts the lane checkout at the owner's own path.
public struct WorkspaceLeaseOfferBuilder: Sendable {
    public let borrow: WorkspaceLeaseBorrowPolicy
    /// The architecture of the borrower's own workspace, offered first.
    public let architecture: String
    /// Whether an emulated guest is acceptable when no native one is free.
    public let allowsEmulation: Bool

    public init(
        borrow: WorkspaceLeaseBorrowPolicy, architecture: String, allowsEmulation: Bool = false
    ) {
        self.borrow = borrow
        self.architecture = WorkspaceLeaseNaming.normalizedArchitecture(architecture)
        self.allowsEmulation = allowsEmulation
    }

    /// The offer for `spec`.
    ///
    /// - Throws: ``WorkspaceLeaseRefusalError`` `unsupportedClass` for the host or a class this
    ///   build cannot name, `servingDisabled` for a class the borrow policy does not allow.
    public func offer(
        for spec: WorkspaceSpec, session: SessionID, ownerGeneration: UInt64?,
        worktree: WorkspaceLeaseWorktree?, leaseID: UUID = UUID(), lockIdentity: String? = nil,
        gateMode: String? = nil, adopt: WorkspaceLeaseAdoption? = nil
    ) throws -> WorkspaceLeaseOffer {
        WorkspaceLeaseOffer(
            leaseID: leaseID, sessionID: session, ownerGeneration: ownerGeneration,
            lockIdentity: lockIdentity,
            spec: try portable(spec, worktree: worktree), gateMode: gateMode, adopt: adopt)
    }

    /// The portable form of `spec`.
    public func portable(_ spec: WorkspaceSpec, worktree: WorkspaceLeaseWorktree?) throws
        -> WorkspaceLeaseSpec
    {
        switch spec {
        case .host:
            throw WorkspaceLeaseRefusalError(.unsupportedClass)
        case .container(let container):
            try admit(container.role)
            return WorkspaceLeaseSpec(
                workspaceClass: container.role, architectures: [architecture],
                allowsEmulation: allowsEmulation, logicalName: container.name,
                image: container.image, cpus: container.cpus, memoryGiB: container.memoryGiB,
                workdir: container.workdir, env: container.env,
                guestUser: container.runAsUID.map {
                    WorkspaceUser(uid: $0, gid: container.runAsGID ?? $0)
                },
                worktree: worktree)
        case .vm(let vm):
            try admit(vm.workspaceClass)
            return WorkspaceLeaseSpec(
                workspaceClass: vm.workspaceClass, architectures: [architecture],
                allowsEmulation: allowsEmulation, logicalName: vm.name,
                image: vm.baseImage.variant.isEmpty ? nil : vm.baseImage.variant,
                cpus: vm.cpus, memoryGiB: vm.memoryGiB, diskGiB: vm.diskGiB, workdir: vm.workdir,
                env: vm.env, worktree: worktree)
        }
    }

    private func admit(_ workspaceClass: WorkspaceClass) throws {
        guard workspaceClass.isLeasable else { throw WorkspaceLeaseRefusalError(.unsupportedClass) }
        guard borrow.allows(workspaceClass) else {
            throw WorkspaceLeaseRefusalError(.servingDisabled, detail: "borrowing \(workspaceClass.rawValue) is off")
        }
    }
}

// MARK: - The grantor's half

/// The grantor's `WorkspaceLeaseSpecResolver` under its serve policy: a portable request becomes a
/// real workspace spec with the host's own image, account and caps, or a refusal.
///
/// The policy is read for every offer, so turning a class off refuses the next offer at once (the
/// leases already granted are the node's to end). The lane checkout is not a mount here: the
/// server mounts it at ``WorkspaceLeaseResolution/guestWorktreePath`` once the grantor's lane
/// has produced it.
public struct PolicyWorkspaceLeaseSpecResolver: WorkspaceLeaseSpecResolver {
    /// The host's choices for what an offer leaves open.
    public struct Defaults: Sendable, Equatable {
        /// The image a container offer that names none runs.
        public var containerImage: String
        public var containerCPUs: Int
        public var containerMemoryGiB: Int
        public var containerIdleTimeout: TimeInterval
        /// A VM offer's resources when it names none.
        public var vmCPUs: Int
        public var vmMemoryGiB: Int
        public var vmIdleTimeout: TimeInterval
        /// The in-guest account a VM lease's commands run as.
        public var vmGuestUser: String

        public init(
            containerImage: String, containerCPUs: Int = ContainerSpec.defaultCPUs,
            containerMemoryGiB: Int = ContainerSpec.defaultMemoryGiB,
            containerIdleTimeout: TimeInterval = 300, vmCPUs: Int = 4, vmMemoryGiB: Int = 8,
            vmIdleTimeout: TimeInterval = 600, vmGuestUser: String = "agent"
        ) {
            self.containerImage = containerImage
            self.containerCPUs = containerCPUs
            self.containerMemoryGiB = containerMemoryGiB
            self.containerIdleTimeout = containerIdleTimeout
            self.vmCPUs = vmCPUs
            self.vmMemoryGiB = vmMemoryGiB
            self.vmIdleTimeout = vmIdleTimeout
            self.vmGuestUser = vmGuestUser
        }
    }

    private let policy: @Sendable () -> WorkspaceLeaseServePolicy
    private let hostArchitecture: String
    private let emulated: Set<String>
    private let defaults: Defaults

    /// - Parameters:
    ///   - policy: read per offer.
    ///   - hostArchitecture: what this host runs natively.
    ///   - emulatedArchitectures: what it can run under emulation, offered only to a request that
    ///     allows it.
    public init(
        policy: @escaping @Sendable () -> WorkspaceLeaseServePolicy, hostArchitecture: String,
        emulatedArchitectures: Set<String> = [], defaults: Defaults
    ) {
        self.policy = policy
        self.hostArchitecture = WorkspaceLeaseNaming.normalizedArchitecture(hostArchitecture)
        self.emulated = Set(emulatedArchitectures.map(WorkspaceLeaseNaming.normalizedArchitecture))
        self.defaults = defaults
    }

    public func resolve(_ spec: WorkspaceLeaseSpec, for offer: WorkspaceLeaseOffer) async throws
        -> WorkspaceLeaseResolution
    {
        guard let kind = spec.requestedClass, kind.isLeasable else {
            throw WorkspaceLeaseRefusalError(.unsupportedClass, detail: spec.workspaceClass)
        }
        let serve = policy()
        guard serve.serves(kind) else {
            throw WorkspaceLeaseRefusalError(.servingDisabled, detail: "\(kind.rawValue) is not served here")
        }
        let (architecture, isEmulated) = try architecture(for: spec)
        let name = WorkspaceLeaseNaming.hostedName(session: offer.sessionID, logicalName: spec.logicalName)
        let guestWorktree = spec.worktree?.guestPath
        let resolved: WorkspaceSpec
        if kind.isContainer {
            resolved = .container(ContainerSpec(
                name: name, image: spec.image.flatMap { $0.isEmpty ? nil : $0 } ?? defaults.containerImage,
                mounts: [], workdir: spec.workdir ?? guestWorktree ?? "/", env: spec.env,
                idleTimeout: defaults.containerIdleTimeout, agentHomeStaging: "", agentHomeWritable: "",
                cpus: clamp(spec.cpus ?? defaults.containerCPUs, to: serve.maxCPUs),
                memoryGiB: clamp(spec.memoryGiB ?? defaults.containerMemoryGiB, to: serve.maxMemoryGiB),
                runAsUID: spec.guestUser?.uid, runAsGID: spec.guestUser?.gid, role: kind))
        } else {
            let guestOS: WorkspaceGuestOS = kind == .macOSVM ? .macOS : .linux
            resolved = .vm(VMSpec(
                name: name, guestOS: guestOS,
                cpus: clamp(spec.cpus ?? defaults.vmCPUs, to: serve.maxCPUs),
                memoryGiB: clamp(spec.memoryGiB ?? defaults.vmMemoryGiB, to: serve.maxMemoryGiB),
                diskGiB: spec.diskGiB.map { clamp($0, to: serve.maxDiskGiB) }, mounts: [],
                workdir: spec.workdir ?? guestWorktree, env: spec.env,
                idleTimeout: defaults.vmIdleTimeout, guestUser: defaults.vmGuestUser,
                baseImage: spec.image.flatMap { $0.isEmpty ? nil : VMBaseImageRef(guestOS: guestOS, variant: $0) }))
        }
        return WorkspaceLeaseResolution(
            spec: resolved, architecture: architecture, emulated: isEmulated,
            guestWorktreePath: guestWorktree)
    }

    /// The first acceptable architecture in the request's preference order: native, or emulated
    /// when the request allows it. A request that names none takes the host's.
    private func architecture(for spec: WorkspaceLeaseSpec) throws -> (String, Bool) {
        guard !spec.architectures.isEmpty else { return (hostArchitecture, false) }
        for raw in spec.architectures {
            let wanted = WorkspaceLeaseNaming.normalizedArchitecture(raw)
            if wanted == hostArchitecture { return (wanted, false) }
            if spec.allowsEmulation, emulated.contains(wanted) { return (wanted, true) }
        }
        throw WorkspaceLeaseRefusalError(
            .unsupportedArchitecture, detail: spec.architectures.joined(separator: ","))
    }

    private func clamp(_ value: Int, to ceiling: Int?) -> Int {
        max(1, ceiling.map { min(value, $0) } ?? value)
    }
}
