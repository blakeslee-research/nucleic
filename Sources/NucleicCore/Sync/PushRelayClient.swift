import Foundation

/// The host's out-of-band push path (docs/CLOUD_INFRA.md §3): upload each paired phone's
/// APNS token to the relay (`POST /v1/push/register`) and ask it to wake a phone that isn't
/// connected when an approval arrives (`POST /v1/push/notify`). The push itself is
/// content-free — the relay holds the APNS key and sends a localized "approval pending"
/// tickle; the phone pulls the real approval over the encrypted channel on open.
///
/// Configured by environment (or the matching defaults keys); absent config disables the
/// whole path, which is today's default until the relay is provisioned.
public struct PushRelayConfig: Sendable {
    public let baseURL: URL
    public let adminSecret: String
    /// Which APNS environment the phone's tokens belong to ("sandbox" for development /
    /// TestFlight-internal builds, "production" for App Store / TestFlight-external).
    public let apnsEnv: String

    public init(baseURL: URL, adminSecret: String, apnsEnv: String = "sandbox") {
        self.baseURL = baseURL
        self.adminSecret = adminSecret
        self.apnsEnv = apnsEnv
    }

    /// Resolve from `NUCLEIC_RELAY_URL` + `NUCLEIC_RELAY_ADMIN_SECRET` (+ optional
    /// `NUCLEIC_APNS_ENV`), falling back to the same-named UserDefaults keys. Nil (the
    /// default) when unconfigured — the host then never touches the network for push.
    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) -> PushRelayConfig? {
        func value(_ key: String) -> String? {
            environment[key] ?? defaults.string(forKey: key)
        }
        guard let raw = value("NUCLEIC_RELAY_URL"), let url = URL(string: raw),
              let secret = value("NUCLEIC_RELAY_ADMIN_SECRET"), !secret.isEmpty
        else { return nil }
        return PushRelayConfig(
            baseURL: url, adminSecret: secret,
            apnsEnv: value("NUCLEIC_APNS_ENV") ?? "sandbox")
    }
}

/// Best-effort relay HTTP client. Failures are swallowed (the phone still works fully on
/// LAN without push); wakes are throttled per device so an approval storm can't hammer
/// APNS — one tickle is enough to bring the user in.
public actor PushRelayClient {
    private let config: PushRelayConfig
    private let session: URLSession
    private var lastWake: [String: Date] = [:]
    /// Tokens already uploaded this run (re-uploading on every reconnect is redundant).
    private var registered: Set<String> = []

    private static let wakeInterval: TimeInterval = 30

    public init(config: PushRelayConfig, session: URLSession = .shared) {
        self.config = config
        self.session = session
    }

    /// Upload a phone's APNS token after its sync Hello. De-duped per (device, token).
    public func registerToken(deviceID: String, token: String) async {
        let key = "\(deviceID):\(token)"
        guard !registered.contains(key) else { return }
        let ok = await post("/v1/push/register", body: [
            "deviceId": deviceID, "token": token, "env": config.apnsEnv,
        ])
        if ok { registered.insert(key) }
    }

    /// Ask the relay to wake a phone (content-free APNS tickle). Throttled per device.
    public func wake(deviceID: String) async {
        let now = Date()
        if let last = lastWake[deviceID], now.timeIntervalSince(last) < Self.wakeInterval { return }
        lastWake[deviceID] = now
        _ = await post("/v1/push/notify", body: ["deviceId": deviceID])
    }

    private func post(_ path: String, body: [String: String]) async -> Bool {
        var request = URLRequest(url: config.baseURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("Bearer \(config.adminSecret)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return http.statusCode == 200
    }
}
