import Foundation

/// A key into a run's host-defined extensions. The host that builds a `RunSpec` (an app, a daemon)
/// defines its own keys; the runtime and backends never see their value types unless they import
/// the host's module.
public protocol RunExtensionKey {
    associatedtype Value: Sendable
    /// What a read returns when the key was never set.
    static var defaultValue: Value { get }
}

/// Typed, `Sendable`, host-owned extension values on a run (the environment-values pattern).
///
/// This is how a host carries its product-specific per-run values — tool bridges, callbacks into
/// its own session machinery — through `RunSpec`/`ResumeSpec` without the runtime naming their
/// types. A value type: copying a spec copies its extensions, and setting a key on one copy never
/// shows through another.
public struct RunExtensions: Sendable {
    private var storage: [ObjectIdentifier: any Sendable] = [:]

    public init() {}

    public subscript<K: RunExtensionKey>(key: K.Type) -> K.Value {
        get { (storage[ObjectIdentifier(key)] as? K.Value) ?? K.defaultValue }
        set { storage[ObjectIdentifier(key)] = newValue }
    }

    /// Whether `key` was explicitly set (to any value, its default included).
    public func contains<K: RunExtensionKey>(_ key: K.Type) -> Bool {
        storage[ObjectIdentifier(key)] != nil
    }

    /// Number of keys explicitly set.
    public var count: Int { storage.count }

    /// True when no key was set.
    public var isEmpty: Bool { storage.isEmpty }
}
