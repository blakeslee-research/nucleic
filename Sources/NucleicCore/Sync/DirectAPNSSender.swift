import CryptoKit
import Foundation

/// One interface for "wake a phone that isn't connected", with two transports behind it:
/// the Cloudflare relay (`PushRelayClient` — the relay holds the APNS key) or this Mac
/// itself (`DirectAPNSSender` — the Mac holds the key and talks to Apple directly, no
/// cloud dependency of ours). Either way the push must transit APNS: iOS gives a
/// backgrounded app no other wake path, LAN or not — "local" here means *no relay*, not
/// *no Apple*.
public protocol ApprovalPushing: Sendable {
    /// A phone's APNS token arrived in its sync Hello. Cloud-side senders mirror it to
    /// their token store; the direct sender needs nothing (the host already has it).
    func registerToken(deviceID: String, token: String) async
    /// Wake one non-connected phone. `token` is the device's APNS token from the paired
    /// store (the relay ignores it and looks up its own copy by `deviceID`).
    func wake(deviceID: String, token: String) async
}

extension PushRelayClient: ApprovalPushing {
    public func wake(deviceID: String, token: String) async { await wake(deviceID: deviceID) }
}

// MARK: - Direct APNS

/// Configuration for sending APNS from this Mac: the `.p8` auth key (by path — keep the
/// file wherever you keep keys; it's read per JWT refresh, so replacing it needs no
/// restart), its Key ID, the Team ID, the push topic (the phone app's bundle id), and
/// which APNS environment the phone builds use.
public struct DirectAPNSConfig: Sendable {
    public let keyPath: String
    public let keyID: String
    public let teamID: String
    public let topic: String
    /// "sandbox" (Xcode dev installs) or "production" (TestFlight / App Store).
    public let apnsEnv: String

    public init(keyPath: String, keyID: String, teamID: String, topic: String, apnsEnv: String = "sandbox") {
        self.keyPath = keyPath
        self.keyID = keyID
        self.teamID = teamID
        self.topic = topic
        self.apnsEnv = apnsEnv
    }

    /// The phone app's bundle id — the only valid `apns-topic` for its pushes.
    public static let defaultTopic = "xyz.blakeslee.nucleic-remote"

    /// Resolve from `NUCLEIC_APNS_KEY_PATH` / `NUCLEIC_APNS_KEY_ID` / `NUCLEIC_APNS_TEAM_ID`
    /// (+ optional `NUCLEIC_APNS_TOPIC`, `NUCLEIC_APNS_ENV`), env first then the same-named
    /// defaults keys — the same pattern as `PushRelayConfig`. Nil when any required part is
    /// missing; the direct path then stays off.
    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) -> DirectAPNSConfig? {
        func value(_ key: String) -> String? {
            let v = environment[key] ?? defaults.string(forKey: key)
            return (v?.isEmpty == false) ? v : nil
        }
        guard let keyPath = value("NUCLEIC_APNS_KEY_PATH"),
              let keyID = value("NUCLEIC_APNS_KEY_ID"),
              let teamID = value("NUCLEIC_APNS_TEAM_ID")
        else { return nil }
        return DirectAPNSConfig(
            keyPath: (keyPath as NSString).expandingTildeInPath,
            keyID: keyID, teamID: teamID,
            topic: value("NUCLEIC_APNS_TOPIC") ?? defaultTopic,
            apnsEnv: value("NUCLEIC_APNS_ENV") ?? "sandbox")
    }

    var host: String {
        apnsEnv == "production" ? "api.push.apple.com" : "api.sandbox.push.apple.com"
    }
}

/// Sends the content-free approval tickle straight from this Mac (token-based APNS auth:
/// an ES256 provider JWT over HTTP/2 — URLSession negotiates h2 natively). Mirrors the
/// worker's `apns.ts` byte-for-byte on the payload so the phone can't tell the paths
/// apart. Best-effort like the relay client: failures are swallowed (the phone still
/// works fully on LAN), wakes are throttled per device.
public actor DirectAPNSSender {
    private let config: DirectAPNSConfig
    private let session: URLSession

    private var cachedJWT: (token: String, issuedAt: Date)?
    private var lastWake: [String: Date] = [:]

    private static let wakeInterval: TimeInterval = 30
    /// Apple requires provider-token refresh at least hourly; refresh at 40 min like the worker.
    private static let jwtLifetime: TimeInterval = 40 * 60

    public init(config: DirectAPNSConfig, session: URLSession = .shared) {
        self.config = config
        self.session = session
    }

    public func wake(deviceID: String, token: String) async {
        let now = Date()
        if let last = lastWake[deviceID], now.timeIntervalSince(last) < Self.wakeInterval { return }
        lastWake[deviceID] = now
        guard let jwt = providerJWT(now: now) else { return }

        var request = URLRequest(url: URL(string: "https://\(config.host)/3/device/\(token)")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("bearer \(jwt)", forHTTPHeaderField: "authorization")
        request.setValue(config.topic, forHTTPHeaderField: "apns-topic")
        request.setValue("alert", forHTTPHeaderField: "apns-push-type")
        request.setValue("10", forHTTPHeaderField: "apns-priority")
        request.httpBody = Self.approvalPayload()
        _ = try? await session.data(for: request)
    }

    /// The same wake "tickle" the relay sends (`apns.ts approvalPayload`): no code,
    /// transcript, or approval detail — the phone localizes `approval.pending` and pulls
    /// the real approval over the encrypted channel on open.
    static func approvalPayload() -> Data {
        let payload: [String: Any] = [
            "aps": [
                "alert": ["loc-key": "approval.pending"],
                "sound": "default",
                "badge": 1,
            ],
        ]
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
    }

    /// Signed, cached ES256 provider JWT. Reads the `.p8` fresh on each refresh so a
    /// replaced key file takes effect without a restart. Nil (→ silent no-send) if the
    /// key file is missing or unparseable.
    private func providerJWT(now: Date) -> String? {
        if let cached = cachedJWT, now.timeIntervalSince(cached.issuedAt) < Self.jwtLifetime {
            return cached.token
        }
        guard let pem = try? String(contentsOfFile: config.keyPath, encoding: .utf8),
              let jwt = Self.signJWT(pem: pem, keyID: config.keyID, teamID: config.teamID, now: now)
        else { return nil }
        cachedJWT = (jwt, now)
        return jwt
    }

    /// Build + sign `header.claims` with the P-256 key. Internal (not private) so tests
    /// can verify the signature and claims against a fixture key.
    static func signJWT(pem: String, keyID: String, teamID: String, now: Date) -> String? {
        guard let key = try? P256.Signing.PrivateKey(pemRepresentation: pem) else { return nil }
        func b64url(_ data: Data) -> String {
            data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let header = b64url(Data(#"{"alg":"ES256","kid":"\#(keyID)"}"#.utf8))
        let claims = b64url(Data(#"{"iss":"\#(teamID)","iat":\#(Int(now.timeIntervalSince1970))}"#.utf8))
        let signingInput = Data("\(header).\(claims)".utf8)
        // CryptoKit's rawRepresentation is r‖s (64 bytes) — exactly the JOSE ES256 form.
        guard let signature = try? key.signature(for: signingInput) else { return nil }
        return "\(header).\(claims).\(b64url(signature.rawRepresentation))"
    }
}

extension DirectAPNSSender: ApprovalPushing {
    public func registerToken(deviceID: String, token: String) async {}  // host already has it
}
