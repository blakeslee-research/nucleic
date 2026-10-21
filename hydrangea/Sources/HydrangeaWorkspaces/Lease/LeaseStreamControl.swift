import Foundation
import HydrangeaProtocol

/// P11 duplex messages inside one run exec's byte streams, never on an ordinary exec.
/// Byte offsets (including headers) are acknowledged by the existing exec channel. Thus a
/// reconnect replays a partial frame exactly and never replays a delivered request or event.
public struct LeaseStreamControl: Sendable, Codable, Equatable {
    public let id: UUID?
    public let method: String?
    public let value: JSONValue
    public let failure: String?
    public init(id: UUID? = nil, method: String? = nil, value: JSONValue = .null,
                failure: String? = nil) {
        self.id = id; self.method = method; self.value = value; self.failure = failure
    }
}

public enum LeaseStreamError: Error, Sendable, Equatable {
    case invalidFrame, oversizedFrame, truncatedFrame, closed, remote(String), busy
}

/// Eight-byte magic/version followed by an unsigned big-endian 32-bit payload length.
/// The magic is validated, not sniffed: only LeaseExecRequest.run enables this parser.
public struct LeaseStreamFramer: Sendable {
    public static let magic = Data([0x48, 0x59, 0x52, 0x55, 0x4e, 0, 1, 0])
    public static let maximumPayload = 4 * 1024 * 1024
    private var buffer = Data()
    public init() {}
    public static func encode(_ message: LeaseStreamControl) throws -> Data {
        let data = try ProtocolJSON.encode(message)
        guard data.count <= maximumPayload else { throw LeaseStreamError.oversizedFrame }
        var frame = magic
        let size = UInt32(data.count)
        frame.append(contentsOf: [UInt8(size >> 24), UInt8((size >> 16) & 255),
                                  UInt8((size >> 8) & 255), UInt8(size & 255)])
        frame.append(data)
        return frame
    }
    public mutating func append(_ bytes: Data) throws -> [LeaseStreamControl] {
        buffer.append(bytes)
        var messages: [LeaseStreamControl] = []
        while buffer.count >= 12 {
            guard buffer.prefix(8) == Self.magic else { throw LeaseStreamError.invalidFrame }
            let size = buffer.dropFirst(8).prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            guard size <= Self.maximumPayload else { throw LeaseStreamError.oversizedFrame }
            guard buffer.count >= 12 + size else { break }
            messages.append(try ProtocolJSON.decode(
                LeaseStreamControl.self, from: Data(buffer.dropFirst(12).prefix(size))))
            buffer = Data(buffer.dropFirst(12 + size))
        }
        return messages
    }
    public func finish() throws {
        guard buffer.isEmpty else { throw LeaseStreamError.truncatedFrame }
    }
}
