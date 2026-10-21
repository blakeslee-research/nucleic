import Foundation
import HydrangeaProtocol

/// What `hydrangead --check` says about the daemon's credentials: which provider logins it holds
/// and in what state, and which static keys are stored. It reads the credential files and the
/// status files the running daemon keeps beside them (``HydrangeadCredentialStatus``); it makes no
/// request and never prints a secret.
public struct HydrangeadCredentialReport: Sendable, Equatable {
    public struct Line: Sendable, Equatable {
        /// The provider's name for a login, the kind for a key.
        public let name: String
        public let summary: String
        /// A login that only `hydrangead login` restores.
        public let needsLogin: Bool
    }

    public let directory: String
    public let logins: [Line]
    public let keys: [Line]

    /// Whether any login needs a new sign-in.
    public var needsLogin: Bool { logins.contains { $0.needsLogin } }

    /// The static-key kinds the credential port serves.
    static let keyKinds: [CredentialKind] = [.anthropicAPIKey, .openAIAPIKey, .xaiAPIKey]

    public static func read(
        configuration: HydrangeadConfiguration,
        providers: [HydrangeadLoginProvider] = HydrangeadLoginProvider.linked,
        now: Date = Date()
    ) -> HydrangeadCredentialReport {
        let store = configuration.credentialStore
        let logins = providers.map { provider -> Line in
            let command = "run `hydrangead login \(provider.name)`"
            let codec = provider.flow.credentialFile
            guard let json = store.read(provider.kind) else {
                return Line(name: provider.name, summary: "not signed in; \(command)", needsLogin: false)
            }
            guard codec.isValidLogin(json) else {
                return Line(
                    name: provider.name,
                    summary: "NEEDS LOGIN: the stored file is not a usable login; \(command)",
                    needsLogin: true)
            }
            let status = store.status(provider.kind)
            if let status, status.state == .needsLogin {
                let written = store.modificationDate(provider.kind)?.timeIntervalSince1970 ?? 0
                if written <= (status.attemptedAt ?? 0) {
                    return Line(
                        name: provider.name,
                        summary: "NEEDS LOGIN: \(status.detail ?? "the refresh token was rejected"); \(command)",
                        needsLogin: true)
                }
            }
            let since = status?.refreshedAt ?? store.modificationDate(provider.kind)?.timeIntervalSince1970
            var summary = "signed in"
            if let since { summary += ", refreshed \(age(now.timeIntervalSince1970 - since)) ago" }
            if let status, status.state == .signedIn, let detail = status.detail {
                summary += "; \(detail)"
            }
            return Line(name: provider.name, summary: summary, needsLogin: false)
        }
        let keys = keyKinds.map { kind -> Line in
            let stored = store.read(kind) != nil
            return Line(name: kind.rawValue, summary: stored ? "stored" : "not stored", needsLogin: false)
        }
        return HydrangeadCredentialReport(directory: store.directory.path, logins: logins, keys: keys)
    }

    /// `seconds` as the largest whole unit: `45s`, `12m`, `3h`, `2d`.
    static func age(_ seconds: TimeInterval) -> String {
        let seconds = max(0, Int(seconds))
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m" }
        if seconds < 86400 { return "\(seconds / 3600)h" }
        return "\(seconds / 86400)d"
    }

    /// The report's lines as `--check` prints them (without the heading).
    public var rendered: [String] {
        var lines = ["  secrets \(directory)"]
        for login in logins { lines.append("  login \(login.name): \(login.summary)") }
        for key in keys { lines.append("  key \(key.name): \(key.summary)") }
        return lines
    }
}
