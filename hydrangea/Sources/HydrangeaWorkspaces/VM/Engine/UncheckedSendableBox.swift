import Foundation

/// Carries a value across an isolation boundary the compiler can't prove safe. Used to hand a
/// freshly-created, not-yet-shared non-`Sendable` VZ object (e.g. `VZMacOSRestoreImage`) out of a
/// framework completion handler through a `CheckedContinuation` — the object is created inside the
/// callback and touched nowhere else until it lands on the engine actor, so the transfer is a
/// disconnected hand-off despite the type lacking a `Sendable` conformance. Portable because
/// ``MacVMSurfaceHost`` names it in a signature.
public struct UncheckedSendableBox<T>: @unchecked Sendable {
    public let value: T
    public init(value: T) { self.value = value }
}
