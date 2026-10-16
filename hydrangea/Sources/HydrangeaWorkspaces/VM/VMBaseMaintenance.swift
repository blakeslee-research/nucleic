import Foundation

/// An opaque handle to a maintenance guest a ``VMBaseMaintenance`` engine booted. The engine keys its
/// own instance on ``id``; nothing else about the guest crosses the port.
public struct VMMaintenanceHandle: Sendable, Hashable {
    public let id: UUID
    /// The pass's label, used only in diagnostics and error text.
    public let label: String
    public let guestOS: WorkspaceGuestOS

    public init(id: UUID = UUID(), label: String, guestOS: WorkspaceGuestOS) {
        self.id = id
        self.label = label
        self.guestOS = guestOS
    }
}

/// A request to boot a guest straight from a base bundle, outside the engine's session registry.
public struct VMMaintenanceBoot: Sendable, Equatable {
    /// The base bundle directory the guest boots read-write.
    public var bundle: URL
    public var guestOS: WorkspaceGuestOS
    public var cpus: Int
    public var memoryGiB: Int
    /// Names the pass in diagnostics and the guest's queue label.
    public var label: String

    public init(bundle: URL, guestOS: WorkspaceGuestOS, cpus: Int, memoryGiB: Int, label: String) {
        self.bundle = bundle
        self.guestOS = guestOS
        self.cpus = max(1, cpus)
        self.memoryGiB = max(1, memoryGiB)
        self.label = label
    }
}

/// What a maintenance guest is doing, for a host's inventory (a running base shown beside the
/// session guests).
public struct VMMaintenanceActivity: Sendable, Equatable {
    /// The opaque name the inventory row keys on.
    public var name: String
    public var guestOS: WorkspaceGuestOS
    /// A short human note ("Starting…", "Installing apps…").
    public var activity: String
    /// The guest is still coming up.
    public var booting: Bool

    public init(name: String, guestOS: WorkspaceGuestOS, activity: String, booting: Bool) {
        self.name = name
        self.guestOS = guestOS
        self.activity = activity
        self.booting = booting
    }
}

/// The narrow engine surface a base-image pipeline drives (C1 plan §2.3, slice D3): boot a guest
/// from a base bundle outside the session registry, wait for its agent, run commands in it, and
/// power it off. The pipeline (M2's `MacOSBaseImageBuilder`, the Linux base build) is written
/// against this rather than against the engine's internals, so it can move without the engine.
///
/// The handle is opaque and every method after ``bootMaintenance(_:)`` takes it. Requirements a
/// later slice adds (surface capture and input for the HID-driven bootstrap) come with defaults.
public protocol VMBaseMaintenance: Sendable {
    /// Boot a guest from `request.bundle`. The guest is not a session VM: it holds no admission slot
    /// and never appears in the engine's registry.
    func bootMaintenance(_ request: VMMaintenanceBoot) async throws -> VMMaintenanceHandle
    /// Wait until the guest's agent answers, or throw once `timeout` passes.
    func awaitMaintenanceReady(_ handle: VMMaintenanceHandle, timeout: TimeInterval) async throws
    /// Run `command` in the guest to completion and return its exit code and output.
    func runMaintenance(
        _ handle: VMMaintenanceHandle, command: String, workdir: String?, env: [String: String]
    ) async throws -> (exitCode: Int32, stdout: String, stderr: String)
    /// Ask the guest to shut down cleanly so the base disk quiesces, forcing it off if it overruns,
    /// and release the handle.
    func shutdownMaintenance(_ handle: VMMaintenanceHandle) async
    /// Cut the guest's power at once and release the handle (the failure path).
    func stopMaintenance(_ handle: VMMaintenanceHandle) async
    /// Publish (or clear, with `nil`) what the maintenance guest is doing, for the host's inventory.
    func setMaintenanceActivity(_ activity: VMMaintenanceActivity?) async
    /// Run `command` in the guest with `stdin` pumped into its standard input (C1 M2: the base app
    /// copy streams a host archive this way). `stdin` is called repeatedly off the caller's executor
    /// and returns the next chunk, or empty data at end of input; the guest's input is closed at the
    /// end of input, on a failed write, or once `stdinTimeout` (measured from the first chunk) passes,
    /// so a stalled guest sees a truncated stream rather than waiting forever. `stdinDelivered` is
    /// `false` when input was cut short.
    func runMaintenance(
        _ handle: VMMaintenanceHandle, command: String, workdir: String?, env: [String: String],
        stdin: @escaping @Sendable () -> Data, stdinTimeout: TimeInterval
    ) async throws -> (exitCode: Int32, stdout: String, stderr: String, stdinDelivered: Bool)
}

/// Why a ``VMBaseMaintenance`` engine refused a request.
public enum VMMaintenanceError: Error, Sendable, Equatable {
    /// The engine does not implement this optional requirement.
    case unsupported(String)
}

extension VMBaseMaintenance {
    /// Default: an inventory that does not list maintenance guests.
    public func setMaintenanceActivity(_ activity: VMMaintenanceActivity?) async {}

    /// Default: an engine with no streaming exec refuses.
    public func runMaintenance(
        _ handle: VMMaintenanceHandle, command: String, workdir: String?, env: [String: String],
        stdin: @escaping @Sendable () -> Data, stdinTimeout: TimeInterval
    ) async throws -> (exitCode: Int32, stdout: String, stderr: String, stdinDelivered: Bool) {
        throw VMMaintenanceError.unsupported("streaming stdin into \"\(handle.label)\"")
    }
}
