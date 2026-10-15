import Foundation

/// A key into ``WorkspaceExtensions``: a type the host defines, naming one provisioning flag or
/// value and its default.
public protocol WorkspaceExtensionKey {
    associatedtype Value: Sendable & Equatable
    static var defaultValue: Value { get }
}

/// The host's provisioning flags on a `ContainerSpec` (C1 plan §1.4), a typed bag in the style of
/// `RunExtensions`: the SDK carries them without knowing what they mean, and the host's
/// `WorkspaceProvisioner` reads them. A key holding its default is not stored, so a spec that sets a
/// flag to its default equals one that never mentions it.
public struct WorkspaceExtensions: Sendable, Equatable {
    private struct Entry: Sendable {
        let value: any Sendable
        let equals: @Sendable (any Sendable) -> Bool
    }

    private var storage: [ObjectIdentifier: Entry] = [:]

    public init() {}

    public subscript<K: WorkspaceExtensionKey>(key: K.Type) -> K.Value {
        get { (storage[ObjectIdentifier(key)]?.value as? K.Value) ?? K.defaultValue }
        set {
            guard newValue != K.defaultValue else {
                storage[ObjectIdentifier(key)] = nil
                return
            }
            storage[ObjectIdentifier(key)] = Entry(
                value: newValue, equals: { ($0 as? K.Value) == newValue })
        }
    }

    /// A copy with `key` set to `value`.
    public func setting<K: WorkspaceExtensionKey>(_ key: K.Type, to value: K.Value)
        -> WorkspaceExtensions
    {
        var copy = self
        copy[key] = value
        return copy
    }

    /// Whether `key` holds a value other than its default.
    public func contains<K: WorkspaceExtensionKey>(_ key: K.Type) -> Bool {
        storage[ObjectIdentifier(key)] != nil
    }

    /// Number of keys holding a value other than their default.
    public var count: Int { storage.count }

    /// True when every key holds its default.
    public var isEmpty: Bool { storage.isEmpty }

    public static func == (lhs: WorkspaceExtensions, rhs: WorkspaceExtensions) -> Bool {
        lhs.storage.count == rhs.storage.count
            && lhs.storage.allSatisfy { key, entry in
                rhs.storage[key].map { entry.equals($0.value) } ?? false
            }
    }
}
