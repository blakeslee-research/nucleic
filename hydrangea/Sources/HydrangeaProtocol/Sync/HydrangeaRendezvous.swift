import Foundation

/// One short-lived, identity-signed route published through Hydrangea rendezvous.
public struct HydrangeaRendezvousEndpoint: Sendable, Codable, Equatable, Hashable {
    public let kind: String
    public let host: String
    public let port: UInt16

    public init(kind: String, host: String, port: UInt16) {
        self.kind = kind
        self.host = host
        self.port = port
    }
}

/// The signed rendezvous body. Discovery is only a routing hint: clients verify this body with a
/// signing key learned through pairing or an authenticated Noise connection, then still require
/// the returned endpoint to authenticate with the peer's pinned Noise static key.
public struct HydrangeaRendezvousRecord: Sendable, Codable, Equatable {
    public static let currentVersion: UInt8 = 1
    public static let maximumEndpointCount = 16
    public static let maximumEncodedBytes = 4_096
    public static let maximumLifetimeMilliseconds: UInt64 = 120_000
    public static let maximumFutureSkewMilliseconds: UInt64 = 30_000
    public static let signingDomain = Data("nucleic-rendezvous-record-v1".utf8) + Data([0])

    public let version: UInt8
    public let hostID: String
    public let signingPublicKey: String
    public let generationID: UInt64
    public let sequence: UInt64
    public let issuedAtMilliseconds: UInt64
    public let expiresAtMilliseconds: UInt64
    public let endpoints: [HydrangeaRendezvousEndpoint]

    public init(
        version: UInt8 = Self.currentVersion,
        hostID: String,
        signingPublicKey: String,
        generationID: UInt64,
        sequence: UInt64,
        issuedAtMilliseconds: UInt64,
        expiresAtMilliseconds: UInt64,
        endpoints: [HydrangeaRendezvousEndpoint]
    ) {
        self.version = version
        self.hostID = hostID
        self.signingPublicKey = signingPublicKey
        self.generationID = generationID
        self.sequence = sequence
        self.issuedAtMilliseconds = issuedAtMilliseconds
        self.expiresAtMilliseconds = expiresAtMilliseconds
        self.endpoints = Self.normalizedEndpoints(endpoints)
    }

    public init(
        version: UInt8 = Self.currentVersion,
        hostID: String,
        signingPublicKey: Data,
        generationID: UInt64,
        sequence: UInt64,
        issuedAtMilliseconds: UInt64,
        expiresAtMilliseconds: UInt64,
        endpoints: [HydrangeaRendezvousEndpoint]
    ) {
        self.init(
            version: version,
            hostID: hostID,
            signingPublicKey: HydrangeaRendezvousEncoding.base64URL(signingPublicKey),
            generationID: generationID,
            sequence: sequence,
            issuedAtMilliseconds: issuedAtMilliseconds,
            expiresAtMilliseconds: expiresAtMilliseconds,
            endpoints: endpoints)
    }

    /// Deterministic v1 CBOR for the record field carried by the HTTP envelope.
    public func canonicalRecordBytes() throws -> Data {
        let normalized = HydrangeaRendezvousRecord(
            version: version,
            hostID: hostID,
            signingPublicKey: signingPublicKey,
            generationID: generationID,
            sequence: sequence,
            issuedAtMilliseconds: issuedAtMilliseconds,
            expiresAtMilliseconds: expiresAtMilliseconds,
            endpoints: endpoints)
        let encoded = try CBOREncoder(wireDialect: .v1).encode(normalized)
        guard encoded.count <= Self.maximumEncodedBytes else {
            throw HydrangeaRendezvousError.recordTooLarge
        }
        return encoded
    }

    /// Domain-separated bytes signed with `DeviceIdentity.signingKey` (Ed25519).
    public func canonicalSigningBytes() throws -> Data {
        Self.signingDomain + (try canonicalRecordBytes())
    }

    /// Canonicalize, order, de-duplicate, and cap untrusted endpoint input before signing it.
    public static func normalizedEndpoints(
        _ endpoints: [HydrangeaRendezvousEndpoint]
    ) -> [HydrangeaRendezvousEndpoint] {
        var seen: Set<HydrangeaRendezvousEndpoint> = []
        let normalized = endpoints.compactMap { endpoint -> HydrangeaRendezvousEndpoint? in
            let kind = endpoint.kind.lowercased()
            guard kind == "lan" || kind == "tailnet", endpoint.port > 0,
                  let host = normalizedHost(endpoint.host)
            else { return nil }
            return HydrangeaRendezvousEndpoint(kind: kind, host: host, port: endpoint.port)
        }.sorted {
            if $0.kind != $1.kind { return $0.kind < $1.kind }
            if $0.host != $1.host { return $0.host < $1.host }
            return $0.port < $1.port
        }
        var result: [HydrangeaRendezvousEndpoint] = []
        result.reserveCapacity(min(maximumEndpointCount, normalized.count))
        for endpoint in normalized where seen.insert(endpoint).inserted {
            result.append(endpoint)
            if result.count == maximumEndpointCount { break }
        }
        return result
    }

    private static func normalizedHost(_ input: String) -> String? {
        var host = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        guard !host.isEmpty, !host.contains("%") else { return nil }
        if let ipv4 = normalizedIPv4(host) { return ipv4 }
        if let ipv6 = normalizedIPv6(host) { return ipv6 }
        // A numeric-looking address rejected above is an unsafe address, not a DNS name.
        if host.contains(":"),
           host.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "0123456789abcdefABCDEF:.").contains($0) }) {
            return nil
        }
        let dottedParts = host.split(separator: ".", omittingEmptySubsequences: false)
        if dottedParts.count == 4, dottedParts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) {
            return nil
        }

        host = host.lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, host.utf8.count <= 253, host != "localhost",
              !host.contains(":"), !host.contains("/"), !host.contains("\\"),
              !host.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.contains)
        else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ label in
            !label.isEmpty && label.utf8.count <= 63
                && label.first != "-" && label.last != "-"
                && label.utf8.allSatisfy {
                    (48...57).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
                }
        }) else { return nil }
        return host
    }

    private static func normalizedIPv4(_ input: String) -> String? {
        let pieces = input.split(separator: ".", omittingEmptySubsequences: false)
        guard pieces.count == 4 else { return nil }
        let bytes = pieces.compactMap { piece -> UInt8? in
            guard !piece.isEmpty, piece.allSatisfy(\.isNumber), let value = UInt8(piece) else {
                return nil
            }
            return value
        }
        guard bytes.count == 4,
              bytes != [0, 0, 0, 0], bytes[0] != 127,
              !(bytes[0] == 169 && bytes[1] == 254),
              !(224...239).contains(bytes[0]), bytes != [255, 255, 255, 255]
        else { return nil }
        return bytes.map(String.init).joined(separator: ".")
    }

    private static func normalizedIPv6(_ input: String) -> String? {
        guard input.contains(":"), let words = parseIPv6(input) else { return nil }
        guard words.contains(where: { $0 != 0 }),
              !(words.dropLast().allSatisfy { $0 == 0 } && words.last == 1),
              (words[0] & 0xffc0) != 0xfe80,
              (words[0] & 0xff00) != 0xff00
        else { return nil }
        if words[0...4].allSatisfy({ $0 == 0 }), words[5] == 0xffff {
            let bytes = [UInt8(words[6] >> 8), UInt8(words[6] & 0xff),
                         UInt8(words[7] >> 8), UInt8(words[7] & 0xff)]
            guard bytes[0] != 127, !(bytes[0] == 169 && bytes[1] == 254),
                  !(224...239).contains(bytes[0])
            else { return nil }
        }

        var bestStart: Int?
        var bestLength = 0
        var index = 0
        while index < words.count {
            guard words[index] == 0 else { index += 1; continue }
            let start = index
            while index < words.count, words[index] == 0 { index += 1 }
            if index - start > bestLength, index - start >= 2 {
                bestStart = start
                bestLength = index - start
            }
        }
        var pieces: [String] = []
        index = 0
        while index < words.count {
            if index == bestStart {
                pieces.append("")
                index += bestLength
                if index == words.count { pieces.append("") }
            } else {
                pieces.append(String(words[index], radix: 16))
                index += 1
            }
        }
        var result = pieces.joined(separator: ":")
        if result.hasPrefix(":") { result.insert(":", at: result.startIndex) }
        if result.hasSuffix(":"), !result.hasSuffix("::") { result.append(":") }
        return result
    }

    private static func parseIPv6(_ input: String) -> [UInt16]? {
        let halves = input.components(separatedBy: "::")
        guard halves.count <= 2 else { return nil }

        func parseHalf(_ half: String) -> [UInt16]? {
            guard !half.isEmpty else { return [] }
            let fields = half.split(separator: ":", omittingEmptySubsequences: false)
            var result: [UInt16] = []
            for (index, field) in fields.enumerated() {
                if field.contains(".") {
                    guard index == fields.count - 1,
                          let ipv4 = normalizedIPv4(String(field))
                    else { return nil }
                    let bytes = ipv4.split(separator: ".").compactMap { UInt8($0) }
                    result.append(UInt16(bytes[0]) << 8 | UInt16(bytes[1]))
                    result.append(UInt16(bytes[2]) << 8 | UInt16(bytes[3]))
                } else {
                    guard (1...4).contains(field.count),
                          let value = UInt16(field, radix: 16)
                    else { return nil }
                    result.append(value)
                }
            }
            return result
        }

        guard let left = parseHalf(halves[0]),
              let right = halves.count == 2 ? parseHalf(halves[1]) : []
        else { return nil }
        if halves.count == 1 { return left.count == 8 ? left : nil }
        guard left.count + right.count < 8 else { return nil }
        return left + Array(repeating: 0, count: 8 - left.count - right.count) + right
    }

    private enum CodingKeys: String, CodingKey {
        case version, hostID, signingPublicKey, generationID, sequence
        case issuedAtMilliseconds, expiresAtMilliseconds, endpoints
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(UInt8.self, forKey: .version)
        hostID = try c.decode(String.self, forKey: .hostID)
        signingPublicKey = try c.decode(String.self, forKey: .signingPublicKey)
        generationID = try c.decode(UInt64.self, forKey: .generationID)
        sequence = try c.decode(UInt64.self, forKey: .sequence)
        issuedAtMilliseconds = try c.decode(UInt64.self, forKey: .issuedAtMilliseconds)
        expiresAtMilliseconds = try c.decode(UInt64.self, forKey: .expiresAtMilliseconds)
        // Preserve the exact untrusted ordering here. Verification compares the carried bytes with
        // a normalized re-encoding, so a signer cannot smuggle a second wire representation.
        endpoints = try c.decode([HydrangeaRendezvousEndpoint].self, forKey: .endpoints)
    }
}

/// JSON envelope stored by the relay. Metadata is duplicated for efficient server checks, but a
/// client accepts it only when every duplicate agrees with the signed CBOR body.
public struct HydrangeaRendezvousEnvelope: Sendable, Codable, Equatable {
    public let record: String
    public let signature: String
    public let hostID: String
    public let generationID: UInt64
    public let sequence: UInt64
    public let expiresAtMilliseconds: UInt64

    public init(
        record: String,
        signature: String,
        hostID: String,
        generationID: UInt64,
        sequence: UInt64,
        expiresAtMilliseconds: UInt64
    ) {
        self.record = record
        self.signature = signature
        self.hostID = hostID
        self.generationID = generationID
        self.sequence = sequence
        self.expiresAtMilliseconds = expiresAtMilliseconds
    }

    public init(signing record: HydrangeaRendezvousRecord, with identity: DeviceIdentity) throws {
        let recordBytes = try record.canonicalRecordBytes()
        let signature = try identity.sign(HydrangeaRendezvousRecord.signingDomain + recordBytes)
        self.init(
            record: HydrangeaRendezvousEncoding.base64URL(recordBytes),
            signature: HydrangeaRendezvousEncoding.base64URL(signature),
            hostID: record.hostID,
            generationID: record.generationID,
            sequence: record.sequence,
            expiresAtMilliseconds: record.expiresAtMilliseconds)
    }

    public func verifiedRecord(
        pinnedSigningPublicKey: Data,
        expectedHostID: String,
        nowMilliseconds: UInt64,
        lastAcceptedSequence: UInt64? = nil
    ) throws -> HydrangeaRendezvousRecord {
        guard Self.isHostID(expectedHostID), hostID == expectedHostID else {
            throw HydrangeaRendezvousError.hostMismatch
        }
        guard let recordBytes = HydrangeaRendezvousEncoding.data(fromBase64URL: record),
              !recordBytes.isEmpty,
              recordBytes.count <= HydrangeaRendezvousRecord.maximumEncodedBytes
        else { throw HydrangeaRendezvousError.recordTooLarge }
        guard let signatureBytes = HydrangeaRendezvousEncoding.data(fromBase64URL: signature),
              signatureBytes.count == 64
        else { throw HydrangeaRendezvousError.invalidSignature }
        let decoded: HydrangeaRendezvousRecord
        do { decoded = try CBORDecoder().decode(HydrangeaRendezvousRecord.self, from: recordBytes) }
        catch { throw HydrangeaRendezvousError.malformedRecord }

        guard decoded.version == HydrangeaRendezvousRecord.currentVersion else {
            throw HydrangeaRendezvousError.unsupportedVersion
        }
        guard decoded.hostID == hostID,
              decoded.generationID == generationID,
              decoded.sequence == sequence,
              decoded.expiresAtMilliseconds == expiresAtMilliseconds
        else { throw HydrangeaRendezvousError.envelopeMismatch }
        guard decoded.hostID == expectedHostID else { throw HydrangeaRendezvousError.hostMismatch }
        guard pinnedSigningPublicKey.count == 32,
              decoded.signingPublicKey
                == HydrangeaRendezvousEncoding.base64URL(pinnedSigningPublicKey)
        else { throw HydrangeaRendezvousError.signingKeyMismatch }
        guard !decoded.endpoints.isEmpty,
              decoded.endpoints.count <= HydrangeaRendezvousRecord.maximumEndpointCount,
              decoded.endpoints == HydrangeaRendezvousRecord.normalizedEndpoints(decoded.endpoints)
        else { throw HydrangeaRendezvousError.invalidEndpoints }
        guard let canonical = try? decoded.canonicalRecordBytes(), canonical == recordBytes else {
            throw HydrangeaRendezvousError.nonCanonicalRecord
        }
        guard decoded.expiresAtMilliseconds >= decoded.issuedAtMilliseconds,
              decoded.expiresAtMilliseconds - decoded.issuedAtMilliseconds
                <= HydrangeaRendezvousRecord.maximumLifetimeMilliseconds
        else { throw HydrangeaRendezvousError.invalidLifetime }
        let latestPermittedIssue = nowMilliseconds
            > UInt64.max - HydrangeaRendezvousRecord.maximumFutureSkewMilliseconds
            ? UInt64.max
            : nowMilliseconds + HydrangeaRendezvousRecord.maximumFutureSkewMilliseconds
        guard decoded.issuedAtMilliseconds <= latestPermittedIssue
        else { throw HydrangeaRendezvousError.futureIssued }
        guard decoded.expiresAtMilliseconds > nowMilliseconds else {
            throw HydrangeaRendezvousError.expired
        }
        if let lastAcceptedSequence, decoded.sequence <= lastAcceptedSequence {
            throw HydrangeaRendezvousError.replayedSequence
        }
        guard DeviceIdentity.verify(
            signatureBytes,
            of: HydrangeaRendezvousRecord.signingDomain + recordBytes,
            publicKey: pinnedSigningPublicKey)
        else { throw HydrangeaRendezvousError.invalidSignature }
        return decoded
    }

    private static func isHostID(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }
}

public enum HydrangeaRendezvousError: Error, Sendable, Equatable {
    case recordTooLarge
    case malformedRecord
    case nonCanonicalRecord
    case unsupportedVersion
    case envelopeMismatch
    case hostMismatch
    case signingKeyMismatch
    case invalidSignature
    case invalidLifetime
    case futureIssued
    case expired
    case replayedSequence
    case invalidEndpoints
}

public enum HydrangeaRendezvousEncoding {
    public static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func data(fromBase64URL value: String) -> Data? {
        var encoded = value
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while encoded.count % 4 != 0 { encoded.append("=") }
        return Data(base64Encoded: encoded)
    }
}
