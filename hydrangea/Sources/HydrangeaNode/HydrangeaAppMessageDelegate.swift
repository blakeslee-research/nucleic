import Foundation
import HydrangeaProtocol

public struct HydrangeaAppMessage: Codable, Sendable, Equatable {
    public let namespace: String
    public let body: JSONValue

    public init(namespace: String, body: JSONValue) {
        self.namespace = namespace
        self.body = body
    }
}

public struct HydrangeaAppMessagePeer: Codable, Sendable, Equatable {
    public let deviceID: String
    public let deviceName: String
    public let grantedScope: DeviceScope

    public init(deviceID: String, deviceName: String, grantedScope: DeviceScope) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.grantedScope = grantedScope
    }
}

public protocol HydrangeaAppMessageDelegate: Sendable {
    func handleAppRequest(
        _ message: HydrangeaAppMessage,
        from peer: HydrangeaAppMessagePeer
    ) async throws

    /// Outbound app events for one peer. The node opens this stream only for a peer that both
    /// negotiated app routing *and* holds `.control` scope — the same two gates an inbound
    /// `handleAppRequest` passes — so an observation-scope viewer never receives app events even
    /// though it can read sessions. A stream is opened per connection and finished when it drops.
    func appEvents(for peer: HydrangeaAppMessagePeer) -> AsyncStream<HydrangeaAppMessage>
}

/// Layer 1's landing zone for inbound app events: opaque bodies retained per authenticated
/// source device and namespace, never opened, with hard caps so a peer cannot grow the
/// embedder's memory just by talking.
///
/// Both caps drop rather than reject: an app message is advisory, and a surface that has fallen
/// behind wants the newest bodies, not the oldest. The type is a plain value so an `@Observable`
/// store can publish it directly.
public struct HydrangeaAppMessageInbox: Sendable, Equatable {
    /// Bodies retained per (device, namespace); appending past this drops the oldest.
    public static let bodyLimit = 64
    /// Namespaces retained per device; appending a new one past this drops the namespace whose
    /// last append is oldest.
    public static let namespaceLimit = 32

    private var storage: [String: [String: [JSONValue]]] = [:]
    /// Namespaces per device in append order, oldest-append first — the eviction order.
    private var recency: [String: [String]] = [:]

    public init() {}

    /// Devices with at least one retained body.
    public var deviceIDs: [String] { Array(storage.keys) }

    /// Everything retained from one device, keyed by namespace. Empty for an unknown device.
    public subscript(deviceID: String) -> [String: [JSONValue]] { storage[deviceID] ?? [:] }

    /// The retained bodies for one (device, namespace), oldest first.
    public func bodies(from deviceID: String, namespace: String) -> [JSONValue] {
        storage[deviceID]?[namespace] ?? []
    }

    public var isEmpty: Bool { storage.isEmpty }

    public mutating func append(_ body: JSONValue, from deviceID: String, namespace: String) {
        var namespaces = storage[deviceID] ?? [:]
        var order = recency[deviceID] ?? []

        var bodies = namespaces[namespace] ?? []
        bodies.append(body)
        if bodies.count > Self.bodyLimit { bodies.removeFirst(bodies.count - Self.bodyLimit) }
        namespaces[namespace] = bodies

        order.removeAll { $0 == namespace }
        order.append(namespace)
        while order.count > Self.namespaceLimit {
            namespaces.removeValue(forKey: order.removeFirst())
        }

        storage[deviceID] = namespaces
        recency[deviceID] = order
    }

    public mutating func removeAll(from deviceID: String) {
        storage.removeValue(forKey: deviceID)
        recency.removeValue(forKey: deviceID)
    }

    public mutating func removeAll() {
        storage.removeAll()
        recency.removeAll()
    }
}
