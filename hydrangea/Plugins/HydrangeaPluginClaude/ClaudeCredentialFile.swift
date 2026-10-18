import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol

/// Claude's credential file, `~/.claude/.credentials.json`: `{ "claudeAiOauth": { accessToken,
/// refreshToken, expiresAt (ms), scopes, subscriptionType? } }` (A2 P10). The newest-wins rule is
/// `HydrangeaProtocol`'s `ClaudeCredentialFormat`, which the phone vault shares; this adds the reads
/// a sign-in host needs. Where the file lives on a host, and the store it is mirrored into, are the
/// host's.
public struct ClaudeCredentialFile: AgentCredentialFileCodec {
    public init() {}

    /// What a refresh needs from a stored login.
    public struct RefreshMaterial: Sendable, Equatable {
        public let refreshToken: String
        public let scopes: [String]
        public let expiresAt: Double

        public init(refreshToken: String, scopes: [String], expiresAt: Double) {
            self.refreshToken = refreshToken
            self.scopes = scopes
            self.expiresAt = expiresAt
        }
    }

    public var homeRelativePath: String { ".claude/.credentials.json" }

    /// A usable OAuth login: a `claudeAiOauth` object with a non-empty access and refresh token.
    public func isValidLogin(_ json: String) -> Bool { ClaudeCredentialFormat.isValidLogin(json) }

    /// `claudeAiOauth.expiresAt`, in milliseconds since the epoch.
    public func freshness(_ json: String) -> Double? { ClaudeCredentialFormat.expiresAt(json) }

    public func shouldReplace(candidate: String, current: String?) -> Bool {
        ClaudeCredentialFormat.shouldReplace(candidate: candidate, current: current)
    }

    public func refreshToken(_ json: String) -> String? { refreshMaterial(json)?.refreshToken }

    /// The current OAuth access token.
    public func accessToken(_ json: String) -> String? {
        guard let data = json.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let oauth = obj["claudeAiOauth"] as? [String: Any],
            let token = oauth["accessToken"] as? String, !token.isEmpty
        else { return nil }
        return token
    }

    /// The refresh token, scopes and expiry of a stored login, or nil when any is missing.
    public func refreshMaterial(_ json: String) -> RefreshMaterial? {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let refreshToken = oauth["refreshToken"] as? String,
              !refreshToken.isEmpty,
              let expiresAt = freshness(json)
        else { return nil }

        let scopes: [String]
        if let values = oauth["scopes"] as? [String] {
            scopes = values.filter { !$0.isEmpty }
        } else if let value = oauth["scopes"] as? String {
            scopes = value.split(whereSeparator: \.isWhitespace).map(String.init)
        } else {
            scopes = []
        }
        guard !scopes.isEmpty else { return nil }
        return RefreshMaterial(
            refreshToken: refreshToken, scopes: scopes, expiresAt: expiresAt)
    }
}
