import Foundation
import HydrangeaProtocol

/// The lineage clock for provider logins that converge across a user's Macs.
///
/// A rotating login has two clocks. Its own freshness (Claude `expiresAt`, Codex `last_refresh`,
/// Grok `expires_at`) advances every time a token is refreshed, which is the right tiebreak between
/// two copies of *one* login. It is the wrong one between two different sign-ins: an old account
/// refreshed a minute ago looks newer than an account signed in an hour ago. The lineage revision is
/// the second clock. It is minted only when the user deliberately establishes a credential (signs
/// in, sets a key) and travels with every Mac-to-Mac seal as `SealedCredentialRecord.lineage`, so
/// the newest sign-in on any Mac becomes the login on every Mac, and refreshes inside that lineage
/// still converge newest-token-wins.
///
/// Stored per kind in `UserDefaults` beside the other credential metadata. The defaults are
/// resolved on every call from a suite name, which keeps the value `Sendable` for the detached
/// Keychain tasks `CredentialProvider` runs in, and lets tests use an isolated suite.
public struct CredentialLineageStore: Sendable {
    /// Provider logins that converge between Macs. Phones and runners keep their own kind sets;
    /// project keys and the Managed Git identity have their own rules.
    public static let macSyncedKinds: [CredentialKind] = [
        .claudeOAuth, .codexAuth, .grokAuth, .anthropicAPIKey, .openAIAPIKey, .xaiAPIKey,
    ]

    /// The rotating kinds, which keep the newest-token rule inside one lineage.
    static let rotatingKinds: Set<CredentialKind> = [.claudeOAuth, .codexAuth, .grokAuth]

    static let keyPrefix = "nucleic.credentialLineage."

    /// Nil ⇒ `UserDefaults.standard`.
    public let suiteName: String?

    public init(suiteName: String? = nil) {
        self.suiteName = suiteName
    }

    private var defaults: UserDefaults {
        suiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
    }

    /// The lineage this device holds for `kind`, or nil when its copy predates lineage tracking or
    /// came from somewhere that doesn't stamp one (an external CLI login, a runner, a phone).
    public func revision(of kind: CredentialKind) -> Date? {
        // Stored as `Date`'s own reference-date interval, so a lineage survives the round trip
        // exactly: lineages are compared for equality across Macs.
        (defaults.object(forKey: Self.keyPrefix + kind.rawValue) as? Double)
            .map(Date.init(timeIntervalSinceReferenceDate:))
    }

    /// Record the lineage of a credential this device now holds.
    public func record(_ revision: Date, for kind: CredentialKind) {
        defaults.set(revision.timeIntervalSinceReferenceDate, forKey: Self.keyPrefix + kind.rawValue)
    }

    /// Mint a new lineage for a credential the user just established on this device.
    @discardableResult
    public func markEstablished(_ kind: CredentialKind, at now: Date = Date()) -> Date {
        // Never move backwards: a clock step must not let an older device's sign-in win.
        let next = revision(of: kind).map { max(now, $0.addingTimeInterval(0.001)) } ?? now
        record(next, for: kind)
        return next
    }

    /// How an incoming record's lineage relates to the one held here.
    public enum Ordering: Sendable, Equatable {
        /// The incoming record carries no lineage. Fall back to the kind's existing rule.
        case unstamped
        /// A newer sign-in than the one held here (or this device has none): it replaces the
        /// local copy whatever the token clocks say.
        case newer
        /// The same sign-in. Compare token clocks as before.
        case same
        /// An older sign-in than the one held here: never land it.
        case older
    }

    public static func order(incoming: Date?, local: Date?) -> Ordering {
        guard let incoming else { return .unstamped }
        guard let local else { return .newer }
        if incoming > local { return .newer }
        if incoming < local { return .older }
        return .same
    }
}
