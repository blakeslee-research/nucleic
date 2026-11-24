import Foundation

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// The fill view's wire types and the executor contract's signed formats (credential vault plan §6.2.4, P1; §8 items 4, 7
// and 10).
//
// **Encoding.** `CBOREncoder(wireDialect: .v1)`, nil fields left out. Every type's `Codable` is written by hand with fixed
// string keys equal to the property names: nothing here relies on synthesised coding, and the two enums with associated
// values (`VaultFillInput`, `VaultFillOutput`) are one map with a `type` text key (see their documentation). Byte fields
// (`Data`) are written as CBOR byte strings (`CBORByteString`); a decoder also reads the integer-array form, as the shared
// decoder does everywhere. Every number is an integer (no `Double` or `Float` appears in this file), so canonical bytes never
// depend on a float encoding.
//
// **Signing.** Each signed type (`VaultExecutorRecord`, `VaultAttestation`, `VaultFillReceipt`) signs
// `signingDomain + canonicalBytes()` with Ed25519, where `canonicalBytes()` is the CBOR map of every field but `signature`
// (the shared encoder orders map keys bytewise by their encoded form, RFC 8949 §4.2.1). Signing and verification fail
// closed: a key that is not 32 bytes or a signature that is not 64 bytes never verifies, and `signed(with:)` refuses a
// signer that returns anything but 64 bytes.
//
// **Limits.** Decoding checks every length and count before it allocates (`VaultFillLimits`), and no message can make
// the decoder trap: integers are converted exactly (an overflow is an error), arrays are counted before they are read, and
// the `decode(message:)` helpers refuse a message over `VaultFillChannel.maximumMessageBytes` and run the audit chain's
// bounded structural check (no float, no tag, no indefinite length, bounded nesting) before the shared parser sees it.
// An error describes a field's name and a length, never a value.
//
// **Never a secret in a description.** `VaultFillPayload` prints as `VaultFillPayload(redacted)` and reflects no children;
// no other type here ever holds a plaintext secret (a fill's box is sealed to the executor).

/// The fill view's constants.
public enum VaultFillChannel {
    /// The live-view namespace (`org.hydrangea.` is reserved for SDK views).
    public static let namespace = "org.hydrangea.vault.fill"
    /// The payload shapes this build speaks.
    public static let version = 1
    /// The largest encoded `VaultFillInput` or `VaultFillOutput` a view carries, in bytes.
    public static let maximumMessageBytes = 16_384
}

/// The caps every type in this file enforces, on encode and on decode.
package enum VaultFillLimits {
    /// Every string: 1 to this many UTF-8 bytes.
    package static let maximumStringBytes = 256
    /// Executor records in one `executors` output.
    package static let maximumExecutorRecords = 64
    /// Fields named in a request or listed in a receipt.
    package static let maximumFields = 8
    /// Entries of a receipt's `checks`.
    package static let maximumChecks = 32
    /// Nonce length.
    package static let nonceByteCount = 16
    /// An Ed25519 or X25519 public key.
    package static let keyByteCount = 32
    /// An attestation digest or element fingerprint (SHA-256 size).
    package static let digestByteCount = 32
    /// An Ed25519 signature: exactly this to verify, at most this on decode.
    package static let signatureByteCount = 64
    /// `Element.frame`: x, y, width, height.
    package static let frameValueCount = 4
    /// The canonical bytes of a signed type.
    package static let maximumCanonicalBytes = 8_192
    /// One value of a `VaultFillPayload` in UTF-8 bytes (`VaultSecret.maxValueBytes`).
    package static let maximumPayloadValueBytes = 4_096
    /// A sealed box's ciphertext: three payload values and their keys, the nonce and the tag, with room to spare.
    package static let maximumCiphertextBytes = 12_800
    /// The shortest ChaChaPoly combined form: a 12-byte nonce and a 16-byte tag.
    package static let minimumCiphertextBytes = 28
    /// Nesting `decode(message:)` accepts (the deepest message here is 4).
    package static let maximumMessageDepth = 8
}

/// Why a fill message could not be encoded, signed or decoded. Carries field names and lengths only.
package enum VaultFillMessageError: Error, Sendable, Equatable {
    case emptyValue(field: String)
    case valueTooLong(field: String, limit: Int)
    case wrongLength(field: String, count: Int)
    case tooManyValues(field: String, count: Int)
    case malformedID(field: String)
    case unknownValue(field: String)
    case badSignatureLength(count: Int)
    case canonicalEncodingTooLarge(count: Int)
    case messageTooLarge(count: Int)
}

// MARK: - Open strings

/// How an executor set the value (`axSet`, `typePid`, `typeUinput`, `dom`). An open string: an unknown mode decodes and
/// round-trips unchanged.
public struct VaultFillMode: RawRepresentable, Sendable, Codable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    /// The macOS accessibility `AXValue` set.
    public static let axSet = VaultFillMode(rawValue: "axSet")
    /// macOS typing into the attested process (`CGEventPostToPid`).
    public static let typePid = VaultFillMode(rawValue: "typePid")
    /// Linux typing through the uinput helper.
    public static let typeUinput = VaultFillMode(rawValue: "typeUinput")
    /// A DOM set by a host-side browser executor.
    public static let dom = VaultFillMode(rawValue: "dom")

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        try vfWrap(decoder) { try vfText(value, "fillMode") }
        self.rawValue = value
    }

    public func encode(to encoder: Encoder) throws {
        try vfText(rawValue, "fillMode")
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// A field of a login a fill can set (`username`, `password`, `totp`). An open string.
public struct VaultFillField: RawRepresentable, Sendable, Codable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let username = VaultFillField(rawValue: "username")
    public static let password = VaultFillField(rawValue: "password")
    public static let totp = VaultFillField(rawValue: "totp")

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        try vfWrap(decoder) { try vfText(value, "field") }
        self.rawValue = value
    }

    public func encode(to encoder: Encoder) throws {
        try vfText(rawValue, "field")
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// MARK: - Executor record

/// An executor's registration: its keys and where it runs, signed by the hosting device's identity key (table X1 checks
/// the signature against the pinned key of `hostDeviceID`).
public struct VaultExecutorRecord: Sendable, Codable, Equatable {
    public static let signingDomain = Data("hydrangea-vault-executor-v1".utf8) + Data([0])

    public var executorID: String          // lowercase UUID
    public var executorClass: String       // e.g. "nucleic.macos-guest-ax", "hydrangea.fake"
    public var tier: String                // "A" | "B" | "C" (VaultGrant.Tier raw value)
    public var signingKey: Data            // Ed25519, 32 bytes, generated where the executor runs
    public var sealingKey: Data            // X25519, 32 bytes
    public var hostDeviceID: String
    public var workspaceID: String?
    public var version: UInt64
    public var signature: Data             // by the HOST device's identity key; empty until signed

    public init(
        executorID: String, executorClass: String, tier: String, signingKey: Data, sealingKey: Data,
        hostDeviceID: String, workspaceID: String? = nil, version: UInt64, signature: Data = Data()
    ) {
        self.executorID = executorID
        self.executorClass = executorClass
        self.tier = tier
        self.signingKey = signingKey
        self.sealingKey = sealingKey
        self.hostDeviceID = hostDeviceID
        self.workspaceID = workspaceID
        self.version = version
        self.signature = signature
    }

    /// The CBOR map of every field but `signature`, nil fields left out. Throws over a cap.
    public func canonicalBytes() throws -> Data {
        try validate()
        return try vfCanonical { try self.encodeBody(to: $0, withSignature: false) }
    }

    /// Signs `signingDomain + canonicalBytes()`. Throws over a cap, when `sign` throws, or when it returns anything but a
    /// 64-byte signature.
    public func signed(with sign: (Data) throws -> Data) throws -> VaultExecutorRecord {
        var copy = self
        copy.signature = try vfSign(domain: Self.signingDomain, canonical: try canonicalBytes(), with: sign)
        return copy
    }

    /// Fails closed on a key or signature of the wrong length and on a record over a cap.
    public func verify(hostSigningPublicKey: Data) -> Bool {
        guard let canonical = try? canonicalBytes() else { return false }
        return vfVerify(
            domain: Self.signingDomain, canonical: canonical, signature: signature, publicKey: hostSigningPublicKey)
    }

    /// Hex SHA-256 of `signingKey` + `sealingKey`, first 16 bytes: what an admission sheet compares.
    public var fingerprint: String {
        vfHex(Data(SHA256.hash(data: signingKey + sealingKey)).prefix(16))
    }

    package func validate() throws {
        try vfLowercaseUUID(executorID, "executorID")
        try vfText(executorClass, "executorClass")
        guard ["A", "B", "C"].contains(tier) else { throw VaultFillMessageError.unknownValue(field: "tier") }
        try vfBytes(signingKey, "signingKey", exactly: VaultFillLimits.keyByteCount)
        try vfBytes(sealingKey, "sealingKey", exactly: VaultFillLimits.keyByteCount)
        try vfText(hostDeviceID, "hostDeviceID")
        try vfText(workspaceID, "workspaceID")
        try vfSignatureAtMost(signature)
    }

    fileprivate enum CodingKeys: String, CodingKey {
        case executorID, executorClass, tier, signingKey, sealingKey, hostDeviceID, workspaceID, version, signature
    }

    fileprivate func encodeBody(to encoder: Encoder, withSignature: Bool) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(executorID, forKey: .executorID)
        try c.encode(executorClass, forKey: .executorClass)
        try c.encode(tier, forKey: .tier)
        try c.encode(CBORByteString(signingKey), forKey: .signingKey)
        try c.encode(CBORByteString(sealingKey), forKey: .sealingKey)
        try c.encode(hostDeviceID, forKey: .hostDeviceID)
        try c.encodeIfPresent(workspaceID, forKey: .workspaceID)
        try c.encode(version, forKey: .version)
        if withSignature { try c.encode(CBORByteString(signature), forKey: .signature) }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            executorID: try c.decode(String.self, forKey: .executorID),
            executorClass: try c.decode(String.self, forKey: .executorClass),
            tier: try c.decode(String.self, forKey: .tier),
            signingKey: try c.vfBytes(.signingKey),
            sealingKey: try c.vfBytes(.sealingKey),
            hostDeviceID: try c.decode(String.self, forKey: .hostDeviceID),
            workspaceID: try c.decodeIfPresent(String.self, forKey: .workspaceID),
            version: try c.decode(UInt64.self, forKey: .version),
            signature: try c.vfBytesIfPresent(.signature) ?? Data())
        try vfWrap(decoder) { try validate() }
    }

    public func encode(to encoder: Encoder) throws {
        try validate()
        try encodeBody(to: encoder, withSignature: true)
    }
}

// MARK: - Attest request and target

/// What the agent's tool call names: a workspace and, optionally, an executor-side element reference.
public struct VaultFillTarget: Sendable, Codable, Equatable {
    public var workspaceID: String
    public var ref: String?                // an executor-side element ref from the agent's dump; nil = the focused element

    public init(workspaceID: String, ref: String? = nil) {
        self.workspaceID = workspaceID
        self.ref = ref
    }

    package func validate() throws {
        try vfText(workspaceID, "workspaceID")
        try vfText(ref, "ref")
    }

    private enum CodingKeys: String, CodingKey { case workspaceID, ref }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            workspaceID: try c.decode(String.self, forKey: .workspaceID),
            ref: try c.decodeIfPresent(String.self, forKey: .ref))
        try vfWrap(decoder) { try validate() }
    }

    public func encode(to encoder: Encoder) throws {
        try validate()
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(workspaceID, forKey: .workspaceID)
        try c.encodeIfPresent(ref, forKey: .ref)
    }
}

/// The broker's request for an attestation of one target, with a fresh nonce.
public struct VaultAttestRequest: Sendable, Codable, Equatable {
    public var executorID: String
    public var nonce: Data                 // 16 bytes
    public var target: VaultFillTarget

    public init(executorID: String, nonce: Data, target: VaultFillTarget) {
        self.executorID = executorID
        self.nonce = nonce
        self.target = target
    }

    package func validate() throws {
        try vfLowercaseUUID(executorID, "executorID")
        try vfBytes(nonce, "nonce", exactly: VaultFillLimits.nonceByteCount)
        try target.validate()
    }

    private enum CodingKeys: String, CodingKey { case executorID, nonce, target }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            executorID: try c.decode(String.self, forKey: .executorID),
            nonce: try c.vfBytes(.nonce),
            target: try c.decode(VaultFillTarget.self, forKey: .target))
        try vfWrap(decoder) { try validate() }
    }

    public func encode(to encoder: Encoder) throws {
        try validate()
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(executorID, forKey: .executorID)
        try c.encode(CBORByteString(nonce), forKey: .nonce)
        try c.encode(target, forKey: .target)
    }
}

// MARK: - Attestation

/// What an executor says about the element it would fill, signed by the executor's signing key. The broker decides on
/// this, never on the agent's description of the page (§3.4 step 2).
public struct VaultAttestation: Sendable, Codable, Equatable {
    public static let signingDomain = Data("hydrangea-vault-attestation-v1".utf8) + Data([0])

    public struct App: Sendable, Codable, Equatable {
        public var bundleID: String?; public var executable: String?; public var teamID: String?
        public var signatureValid: Bool; public var pid: Int32; public var frontmost: Bool

        public init(
            bundleID: String? = nil, executable: String? = nil, teamID: String? = nil,
            signatureValid: Bool, pid: Int32, frontmost: Bool
        ) {
            self.bundleID = bundleID
            self.executable = executable
            self.teamID = teamID
            self.signatureValid = signatureValid
            self.pid = pid
            self.frontmost = frontmost
        }

        package func validate() throws {
            try vfText(bundleID, "app.bundleID")
            try vfText(executable, "app.executable")
            try vfText(teamID, "app.teamID")
        }

        private enum CodingKeys: String, CodingKey {
            case bundleID, executable, teamID, signatureValid, pid, frontmost
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                bundleID: try c.decodeIfPresent(String.self, forKey: .bundleID),
                executable: try c.decodeIfPresent(String.self, forKey: .executable),
                teamID: try c.decodeIfPresent(String.self, forKey: .teamID),
                signatureValid: try c.decode(Bool.self, forKey: .signatureValid),
                pid: try c.decode(Int32.self, forKey: .pid),
                frontmost: try c.decode(Bool.self, forKey: .frontmost))
            try vfWrap(decoder) { try validate() }
        }

        public func encode(to encoder: Encoder) throws {
            try validate()
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encodeIfPresent(bundleID, forKey: .bundleID)
            try c.encodeIfPresent(executable, forKey: .executable)
            try c.encodeIfPresent(teamID, forKey: .teamID)
            try c.encode(signatureValid, forKey: .signatureValid)
            try c.encode(pid, forKey: .pid)
            try c.encode(frontmost, forKey: .frontmost)
        }
    }

    public struct Page: Sendable, Codable, Equatable {
        public var topOrigin: String; public var frameOrigin: String; public var secureContext: Bool
        public var originKey: String?      // Linux: "DocURL" or "URI" (§3.5)

        public init(topOrigin: String, frameOrigin: String, secureContext: Bool, originKey: String? = nil) {
            self.topOrigin = topOrigin
            self.frameOrigin = frameOrigin
            self.secureContext = secureContext
            self.originKey = originKey
        }

        package func validate() throws {
            try vfText(topOrigin, "page.topOrigin")
            try vfText(frameOrigin, "page.frameOrigin")
            try vfText(originKey, "page.originKey")
        }

        private enum CodingKeys: String, CodingKey { case topOrigin, frameOrigin, secureContext, originKey }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                topOrigin: try c.decode(String.self, forKey: .topOrigin),
                frameOrigin: try c.decode(String.self, forKey: .frameOrigin),
                secureContext: try c.decode(Bool.self, forKey: .secureContext),
                originKey: try c.decodeIfPresent(String.self, forKey: .originKey))
            try vfWrap(decoder) { try validate() }
        }

        public func encode(to encoder: Encoder) throws {
            try validate()
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(topOrigin, forKey: .topOrigin)
            try c.encode(frameOrigin, forKey: .frameOrigin)
            try c.encode(secureContext, forKey: .secureContext)
            try c.encodeIfPresent(originKey, forKey: .originKey)
        }
    }

    public struct Element: Sendable, Codable, Equatable {
        public var role: String; public var subrole: String?; public var inputType: String?
        public var autocomplete: String?; public var masked: Bool; public var valueReadable: Bool
        public var length: UInt32; public var focused: Bool; public var enabled: Bool
        public var hitTestVisible: Bool; public var windowMain: Bool?; public var windowMinimized: Bool?
        public var frame: [Int32]          // x, y, w, h in whole points, rounded toward zero; exactly 4 values
        public var windowID: UInt32?

        public init(
            role: String, subrole: String? = nil, inputType: String? = nil, autocomplete: String? = nil,
            masked: Bool, valueReadable: Bool, length: UInt32, focused: Bool, enabled: Bool,
            hitTestVisible: Bool, windowMain: Bool? = nil, windowMinimized: Bool? = nil,
            frame: [Int32], windowID: UInt32? = nil
        ) {
            self.role = role
            self.subrole = subrole
            self.inputType = inputType
            self.autocomplete = autocomplete
            self.masked = masked
            self.valueReadable = valueReadable
            self.length = length
            self.focused = focused
            self.enabled = enabled
            self.hitTestVisible = hitTestVisible
            self.windowMain = windowMain
            self.windowMinimized = windowMinimized
            self.frame = frame
            self.windowID = windowID
        }

        package func validate() throws {
            try vfText(role, "element.role")
            try vfText(subrole, "element.subrole")
            try vfText(inputType, "element.inputType")
            try vfText(autocomplete, "element.autocomplete")
            guard frame.count == VaultFillLimits.frameValueCount else {
                throw VaultFillMessageError.wrongLength(field: "element.frame", count: frame.count)
            }
        }

        private enum CodingKeys: String, CodingKey {
            case role, subrole, inputType, autocomplete, masked, valueReadable, length, focused, enabled
            case hitTestVisible, windowMain, windowMinimized, frame, windowID
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                role: try c.decode(String.self, forKey: .role),
                subrole: try c.decodeIfPresent(String.self, forKey: .subrole),
                inputType: try c.decodeIfPresent(String.self, forKey: .inputType),
                autocomplete: try c.decodeIfPresent(String.self, forKey: .autocomplete),
                masked: try c.decode(Bool.self, forKey: .masked),
                valueReadable: try c.decode(Bool.self, forKey: .valueReadable),
                length: try c.decode(UInt32.self, forKey: .length),
                focused: try c.decode(Bool.self, forKey: .focused),
                enabled: try c.decode(Bool.self, forKey: .enabled),
                hitTestVisible: try c.decode(Bool.self, forKey: .hitTestVisible),
                windowMain: try c.decodeIfPresent(Bool.self, forKey: .windowMain),
                windowMinimized: try c.decodeIfPresent(Bool.self, forKey: .windowMinimized),
                frame: try c.vfArray(Int32.self, .frame, max: VaultFillLimits.frameValueCount),
                windowID: try c.decodeIfPresent(UInt32.self, forKey: .windowID))
            try vfWrap(decoder) { try validate() }
        }

        public func encode(to encoder: Encoder) throws {
            try validate()
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(role, forKey: .role)
            try c.encodeIfPresent(subrole, forKey: .subrole)
            try c.encodeIfPresent(inputType, forKey: .inputType)
            try c.encodeIfPresent(autocomplete, forKey: .autocomplete)
            try c.encode(masked, forKey: .masked)
            try c.encode(valueReadable, forKey: .valueReadable)
            try c.encode(length, forKey: .length)
            try c.encode(focused, forKey: .focused)
            try c.encode(enabled, forKey: .enabled)
            try c.encode(hitTestVisible, forKey: .hitTestVisible)
            try c.encodeIfPresent(windowMain, forKey: .windowMain)
            try c.encodeIfPresent(windowMinimized, forKey: .windowMinimized)
            try c.encode(frame, forKey: .frame)
            try c.encodeIfPresent(windowID, forKey: .windowID)
        }
    }

    public var executorID: String
    public var deviceID: String
    public var workspaceID: String
    public var nonce: Data
    public var atMilliseconds: UInt64
    public var app: App
    public var page: Page?
    public var element: Element
    public var fillMode: VaultFillMode
    public var elementFingerprint: Data    // 32 bytes, executor-defined (pid, URL chain, DOM id, frame, window, AX hash)
    public var signature: Data

    public init(
        executorID: String, deviceID: String, workspaceID: String, nonce: Data, atMilliseconds: UInt64,
        app: App, page: Page? = nil, element: Element, fillMode: VaultFillMode, elementFingerprint: Data,
        signature: Data = Data()
    ) {
        self.executorID = executorID
        self.deviceID = deviceID
        self.workspaceID = workspaceID
        self.nonce = nonce
        self.atMilliseconds = atMilliseconds
        self.app = app
        self.page = page
        self.element = element
        self.fillMode = fillMode
        self.elementFingerprint = elementFingerprint
        self.signature = signature
    }

    /// The CBOR map of every field but `signature`, nil fields left out. Throws over a cap.
    public func canonicalBytes() throws -> Data {
        try validate()
        return try vfCanonical { try self.encodeBody(to: $0, withSignature: false) }
    }

    /// SHA-256 of `canonicalBytes()`; the AAD's `<attestationDigest>`.
    public func digest() throws -> Data {
        Data(SHA256.hash(data: try canonicalBytes()))
    }

    /// Signs `signingDomain + canonicalBytes()`. Throws over a cap, when `sign` throws, or when it returns anything but a
    /// 64-byte signature.
    public func signed(with sign: (Data) throws -> Data) throws -> VaultAttestation {
        var copy = self
        copy.signature = try vfSign(domain: Self.signingDomain, canonical: try canonicalBytes(), with: sign)
        return copy
    }

    /// Fails closed on a key or signature of the wrong length and on an attestation over a cap.
    public func verify(executorSigningKey: Data) -> Bool {
        guard let canonical = try? canonicalBytes() else { return false }
        return vfVerify(
            domain: Self.signingDomain, canonical: canonical, signature: signature, publicKey: executorSigningKey)
    }

    package func validate() throws {
        try vfLowercaseUUID(executorID, "executorID")
        try vfText(deviceID, "deviceID")
        try vfText(workspaceID, "workspaceID")
        try vfBytes(nonce, "nonce", exactly: VaultFillLimits.nonceByteCount)
        try app.validate()
        try page?.validate()
        try element.validate()
        try vfBytes(elementFingerprint, "elementFingerprint", exactly: VaultFillLimits.digestByteCount)
        try vfSignatureAtMost(signature)
    }

    private enum CodingKeys: String, CodingKey {
        case executorID, deviceID, workspaceID, nonce, atMilliseconds, app, page, element, fillMode
        case elementFingerprint, signature
    }

    fileprivate func encodeBody(to encoder: Encoder, withSignature: Bool) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(executorID, forKey: .executorID)
        try c.encode(deviceID, forKey: .deviceID)
        try c.encode(workspaceID, forKey: .workspaceID)
        try c.encode(CBORByteString(nonce), forKey: .nonce)
        try c.encode(atMilliseconds, forKey: .atMilliseconds)
        try c.encode(app, forKey: .app)
        try c.encodeIfPresent(page, forKey: .page)
        try c.encode(element, forKey: .element)
        try c.encode(fillMode, forKey: .fillMode)
        try c.encode(CBORByteString(elementFingerprint), forKey: .elementFingerprint)
        if withSignature { try c.encode(CBORByteString(signature), forKey: .signature) }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            executorID: try c.decode(String.self, forKey: .executorID),
            deviceID: try c.decode(String.self, forKey: .deviceID),
            workspaceID: try c.decode(String.self, forKey: .workspaceID),
            nonce: try c.vfBytes(.nonce),
            atMilliseconds: try c.decode(UInt64.self, forKey: .atMilliseconds),
            app: try c.decode(App.self, forKey: .app),
            page: try c.decodeIfPresent(Page.self, forKey: .page),
            element: try c.decode(Element.self, forKey: .element),
            fillMode: try c.decode(VaultFillMode.self, forKey: .fillMode),
            elementFingerprint: try c.vfBytes(.elementFingerprint),
            signature: try c.vfBytesIfPresent(.signature) ?? Data())
        try vfWrap(decoder) { try validate() }
    }

    public func encode(to encoder: Encoder) throws {
        try validate()
        try encodeBody(to: encoder, withSignature: true)
    }
}

// MARK: - Fill request and payload

/// A request to set sealed fields into the element an attestation described. Not signed: the live view is authenticated
/// by the Noise link, and the box is sealed to the executor's own key with an AAD that binds the nonce, the attestation
/// digest, the entry, its version, the requested fields and `submit` (§3.4 step 3; see `additionalData`).
public struct VaultFillRequest: Sendable, Codable, Equatable {
    /// The sealed box's associated data, in UTF-8: the text below, its parts joined by `|`, in this order:
    ///
    /// 1. the literal `hydrangea-vault-fill-v1`;
    /// 2. the request's nonce, as lowercase hexadecimal;
    /// 3. the attestation digest, as lowercase hexadecimal;
    /// 4. the entry's ID, as a lowercase UUID;
    /// 5. the entry's version, in decimal;
    /// 6. the requested `fields` as a set: their raw values sorted by UTF-8 bytes, duplicates (equal bytes) removed,
    ///    each written as `<its UTF-8 byte count>:<the raw value>`, joined by `,` (an empty set is empty text). The
    ///    count makes the list unambiguous whatever characters a field's text holds;
    /// 7. `submit` as `1` or `0`.
    ///
    /// A box therefore opens only for the request it was sealed for: the request itself is not signed, so a host that
    /// relays it and flips `submit`, or adds, removes or swaps a field, makes the executor's `open` fail. A reordered or
    /// duplicated field list is the same request by design (the order of `fields` carries no meaning) and opens the same
    /// box.
    ///
    /// The sealing side passes the `fields` and `submit` of the request it sends; the opening side (an executor) passes
    /// those of the request it RECEIVED, never values of its own.
    public static func additionalData(
        nonce: Data, attestationDigest: Data, entryID: UUID, version: UInt64,
        fields: [VaultFillField], submit: Bool
    ) -> Data {
        Data(
            ("hydrangea-vault-fill-v1|" + vfHex(nonce) + "|" + vfHex(attestationDigest) + "|"
                + entryID.uuidString.lowercased() + "|" + String(version) + "|" + vfCanonicalFields(fields) + "|"
                + (submit ? "1" : "0")).utf8)
    }

    public var executorID: String
    public var nonce: Data
    public var attestationDigest: Data
    public var entryID: String
    public var entryVersion: UInt64
    public var fields: [VaultFillField]
    public var box: SealedCredentialBox    // plaintext: VaultFillPayload's canonical bytes, sealed to the executor
    public var submit: Bool

    public init(
        executorID: String, nonce: Data, attestationDigest: Data, entryID: String, entryVersion: UInt64,
        fields: [VaultFillField], box: SealedCredentialBox, submit: Bool
    ) {
        self.executorID = executorID
        self.nonce = nonce
        self.attestationDigest = attestationDigest
        self.entryID = entryID
        self.entryVersion = entryVersion
        self.fields = fields
        self.box = box
        self.submit = submit
    }

    package func validate() throws {
        try vfLowercaseUUID(executorID, "executorID")
        try vfBytes(nonce, "nonce", exactly: VaultFillLimits.nonceByteCount)
        try vfBytes(attestationDigest, "attestationDigest", exactly: VaultFillLimits.digestByteCount)
        try vfLowercaseUUID(entryID, "entryID")
        guard fields.count <= VaultFillLimits.maximumFields else {
            throw VaultFillMessageError.tooManyValues(field: "fields", count: fields.count)
        }
        try vfBytes(box.ephemeralPublicKey, "box.ephemeralPublicKey", exactly: VaultFillLimits.keyByteCount)
        guard box.ciphertext.count >= VaultFillLimits.minimumCiphertextBytes,
              box.ciphertext.count <= VaultFillLimits.maximumCiphertextBytes
        else { throw VaultFillMessageError.wrongLength(field: "box.ciphertext", count: box.ciphertext.count) }
    }

    private enum CodingKeys: String, CodingKey {
        case executorID, nonce, attestationDigest, entryID, entryVersion, fields, box, submit
    }

    private enum BoxKeys: String, CodingKey { case ephemeralPublicKey, ciphertext }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let boxContainer = try c.nestedContainer(keyedBy: BoxKeys.self, forKey: .box)
        self.init(
            executorID: try c.decode(String.self, forKey: .executorID),
            nonce: try c.vfBytes(.nonce),
            attestationDigest: try c.vfBytes(.attestationDigest),
            entryID: try c.decode(String.self, forKey: .entryID),
            entryVersion: try c.decode(UInt64.self, forKey: .entryVersion),
            fields: try c.vfArray(VaultFillField.self, .fields, max: VaultFillLimits.maximumFields),
            box: SealedCredentialBox(
                ephemeralPublicKey: try boxContainer.vfBytes(.ephemeralPublicKey),
                ciphertext: try boxContainer.vfBytes(.ciphertext)),
            submit: try c.decode(Bool.self, forKey: .submit))
        try vfWrap(decoder) { try validate() }
    }

    public func encode(to encoder: Encoder) throws {
        try validate()
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(executorID, forKey: .executorID)
        try c.encode(CBORByteString(nonce), forKey: .nonce)
        try c.encode(CBORByteString(attestationDigest), forKey: .attestationDigest)
        try c.encode(entryID, forKey: .entryID)
        try c.encode(entryVersion, forKey: .entryVersion)
        try c.encode(fields, forKey: .fields)
        var boxContainer = c.nestedContainer(keyedBy: BoxKeys.self, forKey: .box)
        try boxContainer.encode(CBORByteString(box.ephemeralPublicKey), forKey: .ephemeralPublicKey)
        try boxContainer.encode(CBORByteString(box.ciphertext), forKey: .ciphertext)
        try c.encode(submit, forKey: .submit)
    }
}

/// What a fill's box holds once opened by the executor: the values to set. The only type in this file that holds a
/// plaintext secret, so it never prints one: `String(describing:)` is `VaultFillPayload(redacted)` and its mirror has no
/// children (`dump` and `Mirror` show nothing). Its canonical bytes (`CBOREncoder(wireDialect: .v1)` of this value, nil
/// fields left out, keys `username`, `password`, `totpCode`) are the box's plaintext.
public struct VaultFillPayload: Sendable, Codable, Equatable, CustomStringConvertible, CustomReflectable {
    public var username: String?; public var password: String?; public var totpCode: String?

    public init(username: String? = nil, password: String? = nil, totpCode: String? = nil) {
        self.username = username
        self.password = password
        self.totpCode = totpCode
    }

    public var description: String { "VaultFillPayload(redacted)" }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    /// The box's plaintext: the CBOR map of the values that are set. Throws when a value is over
    /// `VaultFillLimits.maximumPayloadValueBytes`.
    package func canonicalBytes() throws -> Data {
        try validate()
        return try CBOREncoder(wireDialect: .v1).encode(self)
    }

    /// Reads a box's plaintext. Throws (never traps) on anything but a map of these keys within the caps.
    package init(canonicalBytes: Data) throws {
        guard canonicalBytes.count <= 3 * VaultFillLimits.maximumPayloadValueBytes + 256,
              AuditPayloadPreflight.isAcceptable(canonicalBytes, maximumDepth: 2)
        else { throw VaultFillMessageError.messageTooLarge(count: canonicalBytes.count) }
        self = try CBORDecoder().decode(VaultFillPayload.self, from: canonicalBytes)
    }

    package func validate() throws {
        for (name, value) in [("username", username), ("password", password), ("totpCode", totpCode)] {
            if let value, value.utf8.count > VaultFillLimits.maximumPayloadValueBytes {
                throw VaultFillMessageError.valueTooLong(field: name, limit: VaultFillLimits.maximumPayloadValueBytes)
            }
        }
    }

    private enum CodingKeys: String, CodingKey { case username, password, totpCode }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            username: try c.decodeIfPresent(String.self, forKey: .username),
            password: try c.decodeIfPresent(String.self, forKey: .password),
            totpCode: try c.decodeIfPresent(String.self, forKey: .totpCode))
        try vfWrap(decoder) { try validate() }
    }

    public func encode(to encoder: Encoder) throws {
        try validate()
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(username, forKey: .username)
        try c.encodeIfPresent(password, forKey: .password)
        try c.encodeIfPresent(totpCode, forKey: .totpCode)
    }
}

// MARK: - Receipt

/// What an executor did, signed by its signing key. `outcome` is `filled` or a refusal code of table B (B7, B10).
public struct VaultFillReceipt: Sendable, Codable, Equatable {
    public static let signingDomain = Data("hydrangea-vault-receipt-v1".utf8) + Data([0])

    public var executorID: String
    public var nonce: Data
    public var outcome: String             // "filled" or a refusal code of table B (B7, B10)
    public var filled: [VaultFillField]
    public var checks: [String]            // the §3.5 checks passed, in order
    public var fillMode: VaultFillMode
    public var watch: String?              // "running" | "navigated" | "capped" | "tripped"
    public var atMilliseconds: UInt64
    public var signature: Data

    public init(
        executorID: String, nonce: Data, outcome: String, filled: [VaultFillField], checks: [String],
        fillMode: VaultFillMode, watch: String? = nil, atMilliseconds: UInt64, signature: Data = Data()
    ) {
        self.executorID = executorID
        self.nonce = nonce
        self.outcome = outcome
        self.filled = filled
        self.checks = checks
        self.fillMode = fillMode
        self.watch = watch
        self.atMilliseconds = atMilliseconds
        self.signature = signature
    }

    /// The CBOR map of every field but `signature`, nil fields left out. Throws over a cap.
    public func canonicalBytes() throws -> Data {
        try validate()
        return try vfCanonical { try self.encodeBody(to: $0, withSignature: false) }
    }

    /// Signs `signingDomain + canonicalBytes()`. Throws over a cap, when `sign` throws, or when it returns anything but a
    /// 64-byte signature.
    public func signed(with sign: (Data) throws -> Data) throws -> VaultFillReceipt {
        var copy = self
        copy.signature = try vfSign(domain: Self.signingDomain, canonical: try canonicalBytes(), with: sign)
        return copy
    }

    /// Fails closed on a key or signature of the wrong length and on a receipt over a cap.
    public func verify(executorSigningKey: Data) -> Bool {
        guard let canonical = try? canonicalBytes() else { return false }
        return vfVerify(
            domain: Self.signingDomain, canonical: canonical, signature: signature, publicKey: executorSigningKey)
    }

    package func validate() throws {
        try vfLowercaseUUID(executorID, "executorID")
        try vfBytes(nonce, "nonce", exactly: VaultFillLimits.nonceByteCount)
        try vfText(outcome, "outcome")
        guard filled.count <= VaultFillLimits.maximumFields else {
            throw VaultFillMessageError.tooManyValues(field: "filled", count: filled.count)
        }
        guard checks.count <= VaultFillLimits.maximumChecks else {
            throw VaultFillMessageError.tooManyValues(field: "checks", count: checks.count)
        }
        for check in checks { try vfText(check, "checks") }
        try vfText(watch, "watch")
        try vfSignatureAtMost(signature)
    }

    private enum CodingKeys: String, CodingKey {
        case executorID, nonce, outcome, filled, checks, fillMode, watch, atMilliseconds, signature
    }

    fileprivate func encodeBody(to encoder: Encoder, withSignature: Bool) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(executorID, forKey: .executorID)
        try c.encode(CBORByteString(nonce), forKey: .nonce)
        try c.encode(outcome, forKey: .outcome)
        try c.encode(filled, forKey: .filled)
        try c.encode(checks, forKey: .checks)
        try c.encode(fillMode, forKey: .fillMode)
        try c.encodeIfPresent(watch, forKey: .watch)
        try c.encode(atMilliseconds, forKey: .atMilliseconds)
        if withSignature { try c.encode(CBORByteString(signature), forKey: .signature) }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            executorID: try c.decode(String.self, forKey: .executorID),
            nonce: try c.vfBytes(.nonce),
            outcome: try c.decode(String.self, forKey: .outcome),
            filled: try c.vfArray(VaultFillField.self, .filled, max: VaultFillLimits.maximumFields),
            checks: try c.vfArray(String.self, .checks, max: VaultFillLimits.maximumChecks),
            fillMode: try c.decode(VaultFillMode.self, forKey: .fillMode),
            watch: try c.decodeIfPresent(String.self, forKey: .watch),
            atMilliseconds: try c.decode(UInt64.self, forKey: .atMilliseconds),
            signature: try c.vfBytesIfPresent(.signature) ?? Data())
        try vfWrap(decoder) { try validate() }
    }

    public func encode(to encoder: Encoder) throws {
        try validate()
        try encodeBody(to: encoder, withSignature: true)
    }
}

// MARK: - The view's messages

/// A broker's message to the executor host, on the fill view. Written by hand as **one map with a text key `type`** and,
/// per case, exactly these keys (nil keys are left out; any other key is ignored):
///
///     {"type": "listExecutors", "workspaceID"?: text}
///     {"type": "attest", "request": VaultAttestRequest map}
///     {"type": "fill", "request": VaultFillRequest map}
///     {"type": "cancel", "executorID": text, "nonce": bytes}
///
/// An unknown `type` fails to decode; the view answers it with `refused` reason `unsupported` and does not close.
public enum VaultFillInput: Sendable, Codable, Equatable {
    case listExecutors(workspaceID: String?)
    case attest(VaultAttestRequest)
    case fill(VaultFillRequest)
    case cancel(executorID: String, nonce: Data)

    private enum CodingKeys: String, CodingKey { case type, workspaceID, request, executorID, nonce }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "listExecutors":
            let workspaceID = try c.decodeIfPresent(String.self, forKey: .workspaceID)
            try vfWrap(decoder) { try vfText(workspaceID, "workspaceID") }
            self = .listExecutors(workspaceID: workspaceID)
        case "attest":
            self = .attest(try c.decode(VaultAttestRequest.self, forKey: .request))
        case "fill":
            self = .fill(try c.decode(VaultFillRequest.self, forKey: .request))
        case "cancel":
            let executorID = try c.decode(String.self, forKey: .executorID)
            let nonce = try c.vfBytes(.nonce)
            try vfWrap(decoder) {
                try vfLowercaseUUID(executorID, "executorID")
                try vfBytes(nonce, "nonce", exactly: VaultFillLimits.nonceByteCount)
            }
            self = .cancel(executorID: executorID, nonce: nonce)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: c, debugDescription: "unknown fill input type")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .listExecutors(let workspaceID):
            try vfText(workspaceID, "workspaceID")
            try c.encode("listExecutors", forKey: .type)
            try c.encodeIfPresent(workspaceID, forKey: .workspaceID)
        case .attest(let request):
            try c.encode("attest", forKey: .type)
            try c.encode(request, forKey: .request)
        case .fill(let request):
            try c.encode("fill", forKey: .type)
            try c.encode(request, forKey: .request)
        case .cancel(let executorID, let nonce):
            try vfLowercaseUUID(executorID, "executorID")
            try vfBytes(nonce, "nonce", exactly: VaultFillLimits.nonceByteCount)
            try c.encode("cancel", forKey: .type)
            try c.encode(executorID, forKey: .executorID)
            try c.encode(CBORByteString(nonce), forKey: .nonce)
        }
    }

    /// The encoded message, at most `VaultFillChannel.maximumMessageBytes`. Throws over a cap.
    package func encodedMessage() throws -> Data { try vfEncodeMessage(self) }

    /// Reads a peer's message. Nil for anything over `maximumMessageBytes`, over the structural bounds, malformed, an
    /// unknown `type`, or over a cap; never traps.
    package static func decode(message: Data) -> VaultFillInput? { vfDecodeMessage(message) }
}

/// An executor host's answer to a broker, on the fill view. One map with a text key `type` and, per case, exactly these
/// keys (nil keys are left out; any other key is ignored):
///
///     {"type": "executors", "records": [VaultExecutorRecord map]}   (at most 64)
///     {"type": "attestation", "attestation": VaultAttestation map}
///     {"type": "receipt", "receipt": VaultFillReceipt map}
///     {"type": "refused", "nonce"?: bytes, "reason": text}
///
/// An unknown `type` fails to decode.
public enum VaultFillOutput: Sendable, Codable, Equatable {
    case executors([VaultExecutorRecord])
    case attestation(VaultAttestation)
    case receipt(VaultFillReceipt)
    case refused(nonce: Data?, reason: String)

    private enum CodingKeys: String, CodingKey { case type, records, attestation, receipt, nonce, reason }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "executors":
            self = .executors(
                try c.vfArray(VaultExecutorRecord.self, .records, max: VaultFillLimits.maximumExecutorRecords))
        case "attestation":
            self = .attestation(try c.decode(VaultAttestation.self, forKey: .attestation))
        case "receipt":
            self = .receipt(try c.decode(VaultFillReceipt.self, forKey: .receipt))
        case "refused":
            let nonce = try c.vfBytesIfPresent(.nonce)
            let reason = try c.decode(String.self, forKey: .reason)
            try vfWrap(decoder) {
                if let nonce { try vfBytes(nonce, "nonce", exactly: VaultFillLimits.nonceByteCount) }
                try vfText(reason, "reason")
            }
            self = .refused(nonce: nonce, reason: reason)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: c, debugDescription: "unknown fill output type")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .executors(let records):
            guard records.count <= VaultFillLimits.maximumExecutorRecords else {
                throw VaultFillMessageError.tooManyValues(field: "records", count: records.count)
            }
            try c.encode("executors", forKey: .type)
            try c.encode(records, forKey: .records)
        case .attestation(let attestation):
            try c.encode("attestation", forKey: .type)
            try c.encode(attestation, forKey: .attestation)
        case .receipt(let receipt):
            try c.encode("receipt", forKey: .type)
            try c.encode(receipt, forKey: .receipt)
        case .refused(let nonce, let reason):
            if let nonce { try vfBytes(nonce, "nonce", exactly: VaultFillLimits.nonceByteCount) }
            try vfText(reason, "reason")
            try c.encode("refused", forKey: .type)
            try c.encodeIfPresent(nonce.map(CBORByteString.init), forKey: .nonce)
            try c.encode(reason, forKey: .reason)
        }
    }

    /// The encoded message, at most `VaultFillChannel.maximumMessageBytes`. Throws over a cap.
    package func encodedMessage() throws -> Data { try vfEncodeMessage(self) }

    /// Reads a peer's message. Nil for anything over `maximumMessageBytes`, over the structural bounds, malformed, an
    /// unknown `type`, or over a cap; never traps.
    package static func decode(message: Data) -> VaultFillOutput? { vfDecodeMessage(message) }
}

// MARK: - Shared helpers (file-private)

private func vfWrap(_ decoder: Decoder, _ body: () throws -> Void) throws {
    do {
        try body()
    } catch {
        throw DecodingError.dataCorrupted(.init(
            codingPath: decoder.codingPath, debugDescription: "vault fill message exceeds limits: \(error)"))
    }
}

private func vfText(_ value: String, _ field: String) throws {
    guard !value.isEmpty else { throw VaultFillMessageError.emptyValue(field: field) }
    guard value.utf8.count <= VaultFillLimits.maximumStringBytes else {
        throw VaultFillMessageError.valueTooLong(field: field, limit: VaultFillLimits.maximumStringBytes)
    }
}

private func vfText(_ value: String?, _ field: String) throws {
    if let value { try vfText(value, field) }
}

private func vfBytes(_ value: Data, _ field: String, exactly count: Int) throws {
    guard value.count == count else { throw VaultFillMessageError.wrongLength(field: field, count: value.count) }
}

private func vfLowercaseUUID(_ value: String, _ field: String) throws {
    guard let uuid = UUID(uuidString: value), uuid.uuidString.lowercased() == value else {
        throw VaultFillMessageError.malformedID(field: field)
    }
}

/// The fields as the associated data writes them: sorted by UTF-8 bytes, equal byte strings once (compared as bytes, not
/// as Swift strings, which would treat canonically equivalent text as equal), each `<byte count>:<value>`, joined by `,`.
private func vfCanonicalFields(_ fields: [VaultFillField]) -> String {
    let sorted = fields.map(\.rawValue).sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    var unique: [String] = []
    for value in sorted {
        if let last = unique.last, last.utf8.elementsEqual(value.utf8) { continue }
        unique.append(value)
    }
    return unique.map { String($0.utf8.count) + ":" + $0 }.joined(separator: ",")
}

private func vfSignatureAtMost(_ signature: Data) throws {
    guard signature.count <= VaultFillLimits.signatureByteCount else {
        throw VaultFillMessageError.badSignatureLength(count: signature.count)
    }
}

private func vfSign(domain: Data, canonical: Data, with sign: (Data) throws -> Data) throws -> Data {
    let signature = try sign(domain + canonical)
    guard signature.count == VaultFillLimits.signatureByteCount else {
        throw VaultFillMessageError.badSignatureLength(count: signature.count)
    }
    return signature
}

private func vfVerify(domain: Data, canonical: Data, signature: Data, publicKey: Data) -> Bool {
    guard publicKey.count == VaultFillLimits.keyByteCount,
          signature.count == VaultFillLimits.signatureByteCount
    else { return false }
    return DeviceIdentity.verify(signature, of: domain + canonical, publicKey: publicKey)
}

private func vfHex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
    let digits = Array("0123456789abcdef".utf8)
    var out: [UInt8] = []
    for byte in bytes {
        out.append(digits[Int(byte >> 4)])
        out.append(digits[Int(byte & 0x0f)])
    }
    return String(decoding: out, as: UTF8.self)
}

private struct VaultFillCanonicalBody: Encodable {
    let write: (Encoder) throws -> Void
    func encode(to encoder: Encoder) throws { try write(encoder) }
}

private func vfCanonical(_ write: @escaping (Encoder) throws -> Void) throws -> Data {
    let encoded = try CBOREncoder(wireDialect: .v1).encode(VaultFillCanonicalBody(write: write))
    guard encoded.count <= VaultFillLimits.maximumCanonicalBytes else {
        throw VaultFillMessageError.canonicalEncodingTooLarge(count: encoded.count)
    }
    return encoded
}

private func vfEncodeMessage<T: Encodable>(_ value: T) throws -> Data {
    let encoded = try CBOREncoder(wireDialect: .v1).encode(value)
    guard encoded.count <= VaultFillChannel.maximumMessageBytes else {
        throw VaultFillMessageError.messageTooLarge(count: encoded.count)
    }
    return encoded
}

private func vfDecodeMessage<T: Decodable>(_ message: Data) -> T? {
    guard message.count <= VaultFillChannel.maximumMessageBytes,
          AuditPayloadPreflight.isAcceptable(message, maximumDepth: VaultFillLimits.maximumMessageDepth)
    else { return nil }
    return try? CBORDecoder().decode(T.self, from: message)
}

private extension KeyedDecodingContainer {
    /// A byte field in either form the shared decoder reads (a byte string or an integer array). The length is checked by
    /// the caller's `validate()`; the message size bounds it.
    func vfBytes(_ key: K) throws -> Data {
        try decode(CBORByteString.self, forKey: key).data
    }

    func vfBytesIfPresent(_ key: K) throws -> Data? {
        try decodeIfPresent(CBORByteString.self, forKey: key)?.data
    }

    /// An array whose count is checked before any element is read.
    func vfArray<T: Decodable>(_ type: T.Type, _ key: K, max: Int) throws -> [T] {
        var container = try nestedUnkeyedContainer(forKey: key)
        let count = container.count ?? 0
        guard count <= max else {
            throw DecodingError.dataCorruptedError(
                forKey: key, in: self, debugDescription: "vault fill message exceeds limits: too many values")
        }
        var result: [T] = []
        result.reserveCapacity(count)
        while !container.isAtEnd { result.append(try container.decode(T.self)) }
        return result
    }
}
