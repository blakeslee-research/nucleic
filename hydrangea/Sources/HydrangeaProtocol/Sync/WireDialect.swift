import Foundation

/// The negotiated spelling set for one sync connection.
///
/// Version 1 is the permanently-supported legacy `carbon*` dialect. Version 2 changes only the
/// Hydrangea-owned discriminators and compatibility keys; every decoder accepts both spellings.
public enum HydrangeaWireDialect: Int, Sendable, Codable, CaseIterable {
    case v1 = 1
    case v2 = 2

    public init?(protocolVersion: Int) {
        self.init(rawValue: protocolVersion)
    }
}

extension CodingUserInfoKey {
    static let hydrangeaWireDialect = CodingUserInfoKey(
        rawValue: "com.nucleic.hydrangea.wire-dialect")!
}

extension Encoder {
    var hydrangeaWireDialect: HydrangeaWireDialect {
        userInfo[.hydrangeaWireDialect] as? HydrangeaWireDialect ?? .v1
    }
}
