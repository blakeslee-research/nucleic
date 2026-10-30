import Foundation
import HydrangeaMesh

/// The book-keeping for one wait on an unreachable lock authority (HYDRANGEA_SHARDING §17.3/§17.5):
/// how long, how many attempts, the last cause, when the transcript last heard about it, and when
/// the user is next owed a choice. Pure value logic over an injected `now`, so the throttling and
/// the decision bound are testable without a clock or a mesh.
///
/// The wait itself stays fail-closed: nothing here grants anything. `decisionDue` only makes the
/// card offer "Keep waiting" / "Cancel"; with no answer the caller just keeps retrying.
struct LockAuthorityWaitTracker: Sendable, Equatable {
    /// Seconds between transcript / card-detail updates once the first one is out.
    static let reportInterval: TimeInterval = 15
    /// Seconds a wait runs before the user is offered a choice, and again after "Keep waiting".
    static let decisionBound: TimeInterval = 60

    let authorityID: String
    private(set) var authorityLabel: String
    let startedAt: Date
    private(set) var attempts = 0
    private(set) var lastCause: String?
    private(set) var lastReportedAt: Date?
    private(set) var decisionDeadline: Date
    private var reportedCause: String?
    private var decisionAnnounced = false

    init(authorityID: String, authorityLabel: String, startedAt: Date) {
        self.authorityID = authorityID
        self.authorityLabel = authorityLabel
        self.startedAt = startedAt
        self.decisionDeadline = startedAt.addingTimeInterval(Self.decisionBound)
    }

    func elapsed(at now: Date) -> TimeInterval { max(0, now.timeIntervalSince(startedAt)) }

    /// One acquire that came back unanswered. A nil/empty `authorityLabel` keeps the last known one.
    mutating func recordAttempt(cause: String, authorityLabel: String?) {
        attempts += 1
        lastCause = cause
        if let authorityLabel, !authorityLabel.isEmpty { self.authorityLabel = authorityLabel }
    }

    /// Whether the transcript is due an update: the first attempt always reports; after that, at
    /// most once per ``reportInterval``, and only when the cause moved — a silent identical retry
    /// never adds a row.
    func shouldReport(at now: Date) -> Bool {
        guard attempts > 0 else { return false }
        guard let last = lastReportedAt else { return true }
        guard now.timeIntervalSince(last) >= Self.reportInterval else { return false }
        return lastCause != reportedCause
    }

    mutating func markReported(at now: Date) {
        lastReportedAt = now
        reportedCause = lastCause
    }

    /// The bound has passed with no answer: the card should offer "Keep waiting" / "Cancel".
    func decisionDue(at now: Date) -> Bool { now >= decisionDeadline }

    /// True exactly once per bound, when the decision first becomes due — the moment to say so in
    /// the transcript.
    mutating func takeDecisionAnnouncement(at now: Date) -> Bool {
        guard decisionDue(at: now), !decisionAnnounced else { return false }
        decisionAnnounced = true
        return true
    }

    /// "Keep waiting": the next choice is a full bound away.
    mutating func keepWaiting(at now: Date) {
        decisionDeadline = now.addingTimeInterval(Self.decisionBound)
        decisionAnnounced = false
    }

    /// Whether the card's published detail (attempts, cause) may be refreshed now: the first
    /// time, then at most once per ``reportInterval``. Elapsed time is not part of it — the card
    /// derives that from `startedAt`.
    static func shouldPublish(lastPublishedAt: Date?, at now: Date) -> Bool {
        guard let lastPublishedAt else { return true }
        return now.timeIntervalSince(lastPublishedAt) >= reportInterval
    }

    // MARK: - Wording

    /// Why an acquire went unanswered, from the mesh's connection state for the authority.
    static func cause(for connection: PeerClient.LockAuthorityConnection) -> String {
        switch connection {
        case .connected:
            return "the connection dropped while waiting for an answer"
        case .peerCannotServeLocks:
            return "it is connected but does not support remote file locks"
        case .unknownPeer:
            return "no connection to it is available from this Mac"
        case .notConnected(_, let failure):
            guard let failure else { return "not connected" }
            var text = failure.reason.phrase
            if let endpoint = failure.endpoint { text += " (\(endpoint))" }
            return text
        }
    }

    /// The label a connection state carries for the authority, when it has one.
    static func label(for connection: PeerClient.LockAuthorityConnection) -> String? {
        switch connection {
        case .connected(let label), .peerCannotServeLocks(let label),
            .notConnected(let label, _):
            return label
        case .unknownPeer:
            return nil
        }
    }

    /// The device's label, or a short form of its id when none is known.
    static func displayName(label: String?, authorityID: String) -> String {
        if let label, !label.isEmpty { return label }
        return String(authorityID.prefix(8))
    }

    static func durationText(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total)s" }
        let minutes = total / 60, rest = total % 60
        return rest == 0 ? "\(minutes)m" : "\(minutes)m \(rest)s"
    }

    private var attemptsText: String { "\(attempts) attempt\(attempts == 1 ? "" : "s")" }

    /// The transcript line for the live wait.
    func waitingLine(at now: Date) -> String {
        "Waiting for the lock authority \(authorityLabel) (\(authorityID.prefix(8))) — "
            + "\(lastCause ?? "unreachable"); waited \(Self.durationText(elapsed(at: now))), "
            + "\(attemptsText). Edits to locked files resume when it reconnects."
    }

    /// How a wait ended, for the one-line transcript summary.
    enum End: Equatable, Sendable {
        case acquired
        /// The authority answered, but with a refusal or a cancellation.
        case answered
        case cancelledByUser
        case authorityChanged(to: String?)
        case sessionEnded
    }

    func summary(_ end: End, at now: Date) -> String {
        let waited = Self.durationText(elapsed(at: now))
        let who = authorityLabel
        switch end {
        case .acquired:
            return "Lock acquired from \(who) after waiting \(waited) (\(attemptsText))."
        case .answered:
            return "Lock authority \(who) reconnected after \(waited) but did not grant the lock."
        case .cancelledByUser:
            return "Cancelled the wait for lock authority \(who) after \(waited); the edit was not applied."
        case .authorityChanged(let new):
            return "Lock authority changed from \(who) to \(new ?? "this Mac") after \(waited)."
        case .sessionEnded:
            return "Stopped waiting for lock authority \(who) after \(waited): the chat ended."
        }
    }
}

/// The typed refusal a cancelled authority wait ends in. The edit gates turn it into the agent's
/// tool failure, so it names the lock authority and says plainly that nothing was locked or
/// written — the lock is never taken locally. Worded as a recoverable failure, not a stop order
/// (see `LockDenialWordingTests`).
struct LockAuthorityUnavailable: Error, Equatable, Sendable, CustomStringConvertible {
    let authorityID: String
    let authorityLabel: String
    let files: [String]
    let waited: TimeInterval
    let lastCause: String?

    var agentNotice: String {
        let shown = files.prefix(3).joined(separator: ", ")
            + (files.count > 3 ? ", +\(files.count - 3) more" : "")
        let because = lastCause.map { " (\($0))" } ?? ""
        return "This edit was not applied: the lock authority \(authorityLabel) "
            + "(\(authorityID.prefix(8))) for this project was unreachable for "
            + "\(LockAuthorityWaitTracker.durationText(waited))\(because), and the user cancelled "
            + "the wait. No lock was taken on \(shown) and nothing was written. Leave those files "
            + "as they are and carry on with the rest of your task; the edit can be retried once "
            + "\(authorityLabel) is reachable again."
    }

    var description: String { agentNotice }
}
