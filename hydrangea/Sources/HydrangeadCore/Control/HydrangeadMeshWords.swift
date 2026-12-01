import Foundation
import HydrangeaProtocol
import HydrangeadControl

/// The words of `hydrangead control mesh ...` (node tenancy T4) as control requests: positional
/// arguments, then options in any order. A parser of its own so it is testable without the
/// executable (as ``HydrangeadGrantList`` is); `package`, because only the executable and the
/// tests read it.
///
/// Anything that does not form a request is nil, never a half-built one: an unknown option, an
/// option with no value, a number that is not one (a `--limit` or `--max-bytes` that is not a
/// positive integer, a `--wait` that is negative or not finite: the daemon refuses those anyway,
/// so the command says usage instead of sending them), a `--after` that is not exactly
/// `epoch:generation:sequence`, or the wrong number of positional words.
package struct HydrangeadMeshWords: Equatable {
    package var positional: [String] = []
    package var hosts: [String] = []
    package var project: String?
    package var limit: Int?
    package var maxBytes: Int?
    package var page: String?
    package var after: ControlMeshCursor?
    package var wait: Double?

    /// Whether any option was given (a verb without one keeps its bodiless form).
    package var hasOptions: Bool {
        !hosts.isEmpty || project != nil || limit != nil || maxBytes != nil || page != nil
            || after != nil || wait != nil
    }

    package var query: ControlMeshQuery {
        ControlMeshQuery(
            hosts: hosts.isEmpty ? nil : hosts, project: project, after: after, waitSeconds: wait,
            limit: limit, maxBytes: maxBytes, page: page)
    }

    /// nil for an unknown option, a missing value or a value that does not parse.
    package init?(_ words: ArraySlice<String>) {
        var iterator = words.makeIterator()
        while let word = iterator.next() {
            guard word.hasPrefix("--") else {
                positional.append(word)
                continue
            }
            guard let value = iterator.next() else { return nil }
            switch word {
            case "--host": hosts.append(value)
            case "--project": project = value
            case "--page": page = value
            case "--limit":
                guard let number = Int(value), number > 0 else { return nil }
                limit = number
            case "--max-bytes":
                guard let number = Int(value), number > 0 else { return nil }
                maxBytes = number
            case "--wait":
                guard let seconds = Double(value), seconds.isFinite, seconds >= 0 else { return nil }
                wait = seconds
            case "--after":
                let parts = value.split(separator: ":", omittingEmptySubsequences: false)
                guard parts.count == 3, let epoch = UInt64(parts[0]),
                    let generation = UInt64(parts[1]), let sequence = UInt64(parts[2])
                else { return nil }
                after = ControlMeshCursor(epoch: epoch, generation: generation, sequence: sequence)
            default: return nil
            }
        }
    }

    /// `peers|sessions|transcript|presence|diff ...`, the words after `mesh`; nil when they do
    /// not form a request. (`follow` loops, so it is not a request: see ``followTarget(_:)``.)
    package static func request(_ words: ArraySlice<String>) -> ControlRequest? {
        guard let verb = words.first, let parsed = HydrangeadMeshWords(words.dropFirst()) else { return nil }
        let positional = parsed.positional
        switch verb {
        case "peers":
            guard positional.isEmpty else { return nil }
            return parsed.hasOptions ? .meshPeersQuery(parsed.query) : .meshPeers
        case "sessions":
            guard positional.isEmpty else { return nil }
            return parsed.hasOptions ? .meshSessionsQuery(parsed.query) : .meshSessions
        case "presence":
            guard positional.isEmpty else { return nil }
            return parsed.hasOptions ? .meshPresenceQuery(parsed.query) : .meshPresence
        case "transcript":
            guard positional.count == 2 || positional.count == 3 else { return nil }
            var after: UInt64?
            if positional.count == 3 {
                guard let number = UInt64(positional[2]) else { return nil }
                after = number
            }
            return .meshTranscript(
                ControlMeshTranscriptRequest(
                    host: positional[0], sessionID: SessionID(rawValue: positional[1]), after: after,
                    limit: parsed.limit, maxBytes: parsed.maxBytes, waitSeconds: parsed.wait))
        case "diff":
            guard positional.count == 2 else { return nil }
            return .meshDiff(
                ControlMeshDiffRequest(
                    host: positional[0], sessionID: SessionID(rawValue: positional[1]),
                    maxBytes: parsed.maxBytes))
        default: return nil
        }
    }

    /// The host and session of `follow <host> <session>`, the words after `mesh`; nil for
    /// anything else (`follow` takes no options).
    package static func followTarget(_ words: ArraySlice<String>) -> (host: String, session: SessionID)? {
        let words = Array(words)
        guard words.count == 3, words[0] == "follow", !words[1].hasPrefix("--"), !words[2].hasPrefix("--")
        else { return nil }
        return (words[1], SessionID(rawValue: words[2]))
    }
}
