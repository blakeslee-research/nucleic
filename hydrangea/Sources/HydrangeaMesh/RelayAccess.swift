import Foundation
import HydrangeaProtocol

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The host's data-path relay account (mesh P2, distinct from `PushRelayClient`'s push
/// credential): the proof-of-possession enrollment that binds this Mac to its relay room,
/// and the token mint that admits devices to it.
///
/// Enrollment (`cloud/nucleic-edge/src/relayEnroll.ts`) is an X25519 challenge: the room is
/// `sha256(host static public key)` — a *public* value that rides in every pairing QR — so
/// the relay only hands out the room's host credential to a caller that proves it holds the
/// matching static *private* key. The credential (`hostId.secret`) lives in the login
/// Keychain and is presented as a bearer to `POST /v1/relay/token`, whose minted membership
/// tokens are what devices (and this Mac itself, `role: host`) later trade for connection
/// tokens. Tokens authorize room admission only; every frame is Noise-E2EE.
public actor RelayAccess {
    public enum MembershipPurpose: String, Sendable, Codable {
        case pair
    }

    public enum RendezvousPublishResult: Sendable, Equatable {
        case published
        case staleSequence
    }

    /// Resolve the relay base URL for the data path: the dev override
    /// (`NUCLEIC_RELAY_URL` env var, then the same-named defaults key the dev Settings
    /// field writes) or the production relay. Unlike push, there is no enable gate here —
    /// the data path is gated by the Connection-methods checkbox (`SyncTransportSetting`).
    public static func resolveBaseURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) -> URL {
        let override = environment["NUCLEIC_RELAY_URL"] ?? defaults.string(forKey: "NUCLEIC_RELAY_URL")
        return RelayAPI.baseURL((override?.isEmpty == false) ? override : nil)
    }

    public let baseURL: URL
    /// True when `baseURL` is a dev/self-host override that paired devices must also be told
    /// about (stamped into `WireRelayMembership.url` / the pairing QR).
    public var urlOverride: String? {
        baseURL == RelayAPI.defaultBaseURL ? nil : baseURL.absoluteString
    }

    private let identity: DeviceIdentity
    private let session: URLSession
    private let secretStore: any VerifiedSecretStore
    private var credential: RelayRoomCredential?
    private var credentialLoadFailure: String?
    /// Enrollment backoff so an unreachable relay isn't hammered by every mint attempt.
    private var lastEnrollAttempt: Date?
    private static let enrollRetryInterval: TimeInterval = 60

    public init(
        identity: DeviceIdentity,
        baseURL: URL? = nil,
        secretStore: any VerifiedSecretStore,
        session: URLSession = .shared
    ) {
        self.identity = identity
        self.baseURL = baseURL ?? Self.resolveBaseURL()
        self.secretStore = secretStore
        self.session = session
        do {
            self.credential = try RelayRoomCredentialStore.load(from: secretStore)
            self.credentialLoadFailure = nil
        } catch {
            self.credential = nil
            self.credentialLoadFailure = String(describing: error)
        }
    }

    public enum Error: Swift.Error, LocalizedError {
        case enrollFailed(String)
        case mintFailed(String)
        case rendezvousFailed(String)
        case revokeFailed(String)

        public var errorDescription: String? {
            switch self {
            case .enrollFailed(let why): "Relay enrollment failed: \(why)"
            case .mintFailed(let why): "Relay token mint failed: \(why)"
            case .rendezvousFailed(let why): "Relay rendezvous failed: \(why)"
            case .revokeFailed(let why): "Relay membership revoke failed: \(why)"
            }
        }
    }

    /// This host's room — the same string as `DeviceIdentity.hostID`.
    public nonisolated var roomID: String { identity.hostID }

    /// Mint a long-lived membership token for a device in this host's room, enrolling first
    /// when no credential is cached. A 401 means the credential lapsed server-side (KV TTL
    /// after a long dark spell): re-enroll once and retry.
    public func mintMembership(
        deviceID: String,
        role: String = "client",
        purpose: MembershipPurpose? = nil
    ) async throws -> WireRelayMembership {
        let credential = try await ensureEnrolled()
        do {
            return try await mint(
                deviceID: deviceID, role: role, purpose: purpose, bearer: credential.bearer)
        } catch Error.mintFailed(let why) where why.contains("401") {
            self.credential = nil
            // Bypass the enrollment backoff: the 401 itself just proved the relay reachable —
            // the credential lapsed server-side, and gating the re-enroll behind a stale
            // "unreachable" window would fail this mint for no reason.
            let fresh = try await enroll(force: true)
            return try await mint(
                deviceID: deviceID, role: role, purpose: purpose, bearer: fresh.bearer)
        }
    }

    /// Publish this host's identity-signed, short-lived route set. A 409 is returned as data so
    /// the publisher can advance its monotonic sequence and retry exactly once.
    public func publishRendezvous(
        _ envelope: HydrangeaRendezvousEnvelope
    ) async throws -> RendezvousPublishResult {
        let credential = try await ensureEnrolled()
        var request = URLRequest(url: Self.rendezvousURL(baseURL: baseURL, hostID: roomID))
        request.httpMethod = "PUT"
        request.timeoutInterval = 10
        request.setValue("Bearer \(credential.bearer)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body = try JSONEncoder().encode(envelope)
        guard body.count <= 8_192 else { throw Error.rendezvousFailed("body exceeds 8 KiB") }
        request.httpBody = body
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw Error.rendezvousFailed("non-HTTP response")
        }
        switch http.statusCode {
        case 204: return .published
        case 409: return .staleSequence
        default: throw Error.rendezvousFailed("publish status \(http.statusCode)")
        }
    }

    /// Best-effort host cleanup for the currently published record.
    public func deleteRendezvous() async throws {
        let credential = try await ensureEnrolled()
        var request = URLRequest(url: Self.rendezvousURL(baseURL: baseURL, hostID: roomID))
        request.httpMethod = "DELETE"
        request.timeoutInterval = 10
        request.setValue("Bearer \(credential.bearer)", forHTTPHeaderField: "Authorization")
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 204 else {
            throw Error.rendezvousFailed(
                "delete status \((response as? HTTPURLResponse)?.statusCode ?? -1)")
        }
    }

    /// Owner-authorized revocation in this host's own relay room.
    public func revokeMembership(deviceID: String) async throws {
        let credential = try await ensureEnrolled()
        var request = URLRequest(url: baseURL
            .appendingPathComponent("v1")
            .appendingPathComponent("relay")
            .appendingPathComponent("revoke"))
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("Bearer \(credential.bearer)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["deviceId": deviceID])
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw Error.revokeFailed(
                "status \((response as? HTTPURLResponse)?.statusCode ?? -1)")
        }
    }

    /// Membership-authorized fetch. Every non-200 status deliberately collapses to absence; the
    /// caller treats transport/decode failures the same way and continues to ordinary Relay.
    public static func fetchRendezvous(
        hostID: String,
        membershipToken: String,
        baseURL: URL,
        session: URLSession = .shared
    ) async throws -> HydrangeaRendezvousEnvelope? {
        var request = URLRequest(url: rendezvousURL(baseURL: baseURL, hostID: hostID))
        request.httpMethod = "GET"
        request.timeoutInterval = 3
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("Bearer \(membershipToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        return try JSONDecoder().decode(HydrangeaRendezvousEnvelope.self, from: data)
    }

    private nonisolated static func rendezvousURL(baseURL: URL, hostID: String) -> URL {
        baseURL.appendingPathComponent("v1")
            .appendingPathComponent("relay")
            .appendingPathComponent("rendezvous")
            .appendingPathComponent(hostID)
    }

    /// Fetch this host's room-lifecycle event trail from the relay (`/v1/relay/roomlog`) —
    /// the cloud half of the mesh-log export. Returns the raw JSON body
    /// (`{"events":[{"at":ms,"ev":"…"}]}`); throws when unenrolled/unreachable — the export
    /// notes the miss rather than failing.
    public func fetchRoomLog() async throws -> Data {
        let credential = try await ensureEnrolled()
        var request = URLRequest(url: baseURL.appendingPathComponent("/v1/relay/roomlog"))
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("Bearer \(credential.bearer)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw Error.mintFailed("roomlog status \((response as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        return data
    }

    // MARK: - Enrollment (PoP)

    private func ensureEnrolled() async throws -> RelayRoomCredential {
        if let credentialLoadFailure {
            throw Error.enrollFailed("credential store unavailable: \(credentialLoadFailure)")
        }
        if let credential { return credential }
        return try await enroll()
    }

    private func enroll(force: Bool = false) async throws -> RelayRoomCredential {
        let now = Date()
        if !force, let last = lastEnrollAttempt, now.timeIntervalSince(last) < Self.enrollRetryInterval {
            throw Error.enrollFailed("relay unreachable (retrying shortly)")
        }
        lastEnrollAttempt = now

        let staticKeyB64 = RelayEnrollment.staticKeyEncoding(identity.staticPublicKey)
        let challenge = try await postJSON(
            "/v1/relay/enroll/challenge", body: ["staticKey": staticKeyB64],
            label: "challenge request")
        guard let challengeID = challenge["challengeId"] as? String,
              let ephB64 = challenge["ephemeralPublicKey"] as? String,
              let ephemeralPublicKey = Data(base64URLNoPad: ephB64)
        else { throw Error.enrollFailed("malformed challenge") }

        let proof = try RelayEnrollment.proof(
            staticKey: identity.staticKey, ephemeralPublicKey: ephemeralPublicKey,
            staticKeyB64: staticKeyB64)
        let enrolled = try await postJSON(
            "/v1/relay/enroll",
            body: ["challengeId": challengeID, "proof": proof.base64URLNoPadEncoded],
            label: "proof rejected")
        guard let hostID = enrolled["hostId"] as? String,
              let secret = enrolled["hostSecret"] as? String,
              let roomID = enrolled["roomId"] as? String, roomID == identity.hostID
        else { throw Error.enrollFailed("malformed enrollment response") }

        let fresh = RelayRoomCredential(hostID: hostID, secret: secret)
        do { try RelayRoomCredentialStore.save(fresh, to: secretStore) }
        catch { throw Error.enrollFailed("credential store write failed: \(error)") }
        credential = fresh
        lastEnrollAttempt = nil
        return fresh
    }

    // MARK: - Minting

    private func mint(
        deviceID: String,
        role: String,
        purpose: MembershipPurpose?,
        bearer: String
    ) async throws -> WireRelayMembership {
        var request = URLRequest(url: baseURL.appendingPathComponent("/v1/relay/token"))
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body = ["deviceId": deviceID, "role": role]
        if let purpose { body["purpose"] = purpose.rawValue }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            // Carry the specific transport failure (DNS, TLS, timeout) like `postJSON` does —
            // "relay unreachable" alone made the Settings status row undiagnosable.
            throw Error.mintFailed("transport error: \(error)")
        }
        guard let http = response as? HTTPURLResponse else { throw Error.mintFailed("non-HTTP response") }
        guard http.statusCode == 200 else { throw Error.mintFailed("status \(http.statusCode)") }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = json["token"] as? String
        else { throw Error.mintFailed("malformed mint response") }
        return WireRelayMembership(
            roomID: roomID, token: token, url: urlOverride, exp: json["exp"] as? Double)
    }

    /// POST `body` as JSON and decode the JSON reply. On failure the thrown `enrollFailed`
    /// carries the *specific* cause — transport error (the URLSession/libcurl leg, which is the
    /// weak point in a fully-static musl build), a non-200 status (relay reachable but rejecting),
    /// or a malformed body — prefixed by `label` so a Settings status row / the runner's boot log
    /// says which step and why, not just an opaque "challenge request".
    private func postJSON(
        _ path: String, body: [String: String], label: String
    ) async throws -> [String: Any] {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw Error.enrollFailed("\(label): transport error: \(error)")
        }
        guard let http = response as? HTTPURLResponse else {
            throw Error.enrollFailed("\(label): non-HTTP response")
        }
        guard http.statusCode == 200 else {
            let snippet = String(data: data, encoding: .utf8)?.prefix(200) ?? ""
            throw Error.enrollFailed("\(label): HTTP \(http.statusCode) \(snippet)")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Error.enrollFailed("\(label): malformed response body")
        }
        return json
    }
}

/// The room credential (`hostId` + secret) minted by PoP enrollment, presented as
/// `Bearer <hostId>.<secret>` to `/v1/relay/token`. Persisted in Nucleic’s secret store,
/// separate from the push credential (`RelayCredentialStore`) — the two enrollments have
/// different scopes and lifecycles.
struct RelayRoomCredential: Sendable {
    let hostID: String
    let secret: String

    var bearer: String { "\(hostID).\(secret)" }
}

public enum RelayRoomCredentialStore {
    public static let account = "com.nucleic.host.relay-room-credential"

    public enum Error: Swift.Error, Sendable, Equatable {
        case readFailed(SecretStoreFailure)
        case invalidMaterial
        case writeFailed(SecretStoreFailure)
        case removeFailed(SecretStoreFailure)
    }

    static func load(from store: any VerifiedSecretStore) throws -> RelayRoomCredential? {
        switch store.readSecret(service: nil, account: account) {
        case .absent:
            return nil
        case .failure(let failure):
            throw Error.readFailed(failure)
        case .present(let data):
            guard let joined = String(data: data, encoding: .utf8),
                  let dot = joined.firstIndex(of: "."),
                  dot != joined.startIndex,
                  joined.index(after: dot) != joined.endIndex
            else { throw Error.invalidMaterial }
            return RelayRoomCredential(
                hostID: String(joined[..<dot]),
                secret: String(joined[joined.index(after: dot)...]))
        }
    }

    static func save(
        _ credential: RelayRoomCredential, to store: any VerifiedSecretStore
    ) throws {
        switch store.writeSecret(
            service: nil, account: account, data: Data(credential.bearer.utf8))
        {
        case .success:
            return
        case .failure(let failure):
            throw Error.writeFailed(failure)
        }
    }

    public static func clear(from store: any VerifiedSecretStore) throws {
        switch store.removeSecret(service: nil, account: account) {
        case .success:
            return
        case .failure(let failure):
            throw Error.removeFailed(failure)
        }
    }
}

// base64url helpers matching the Worker's `b64urlEncode`/`b64Decode` (no padding).
extension Data {
    public init?(base64URLNoPad string: String) {
        var b64 = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64.append("=") }
        self.init(base64Encoded: b64)
    }

    public var base64URLNoPadEncoded: String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
