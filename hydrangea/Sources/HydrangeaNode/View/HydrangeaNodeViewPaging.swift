import Foundation
import HydrangeaProtocol
import HydrangeaMesh

/// Byte counting, page tokens and the cuts of the node view layer (tenancy T4, plan §7.2.3).
///
/// Bytes are counted as the `JSONEncoder` size of each summary, project, event, card or host, which is at least its CBOR
/// size, so an answer under `maxBytes` fits the control frame and is close to the characters a gateway tool result spends.
/// A page always holds at least one entry so paging advances, except that an entry larger than the hard cap
/// (`HydrangeaNodeViewLimits.maxPageBytes`) is never served: it is skipped and the answer says so (`truncated`, or
/// `missed` for a transcript), so no answer can outgrow the transport whatever one host sends.
enum HydrangeaNodeViewPaging {
    /// A value that cannot be encoded counts as too large to serve (fail closed).
    static let unencodable = Int.max / 4

    static func size<T: Encodable>(of value: T, encoder: JSONEncoder) -> Int {
        (try? encoder.encode(value).count) ?? unencodable
    }

    /// `requested` (or `fallback` when nil), at least 1 and at most `cap`.
    static func clamp(_ requested: Int?, fallback: Int, cap: Int) -> Int {
        max(1, min(requested ?? fallback, max(1, cap)))
    }

    /// The prefix of `items` that fits `limit` entries and `maxBytes`, at least one entry; entries over `hardCap` are
    /// skipped and reported as `truncated`.
    static func cut<T>(
        _ items: [T], limit: Int, maxBytes: Int, hardCap: Int, size: (T) -> Int
    ) -> (taken: [T], truncated: Bool) {
        var taken: [T] = []
        var bytes = 0
        var truncated = false
        for item in items {
            let itemBytes = size(item)
            if itemBytes > hardCap {
                truncated = true
                continue
            }
            if !taken.isEmpty, taken.count >= limit || bytes + itemBytes > maxBytes {
                truncated = true
                break
            }
            taken.append(item)
            bytes += itemBytes
        }
        return (taken, truncated)
    }

    /// The encodable stand-in counted for one host entry (`HydrangeaNodeViewHost` itself is not `Encodable`).
    struct HostSizing: Encodable {
        let deviceID: String
        let label: String
        let kind: PeerKind
        let connected: Bool
        let transport: SyncTransportHint?
        let grantedScope: DeviceScope?
        let dialFailure: PeerDialFailure?
        let sessionListReceived: Bool
        let servesTranscripts: Bool

        init(_ host: HydrangeaNodeViewHost) {
            deviceID = host.deviceID
            label = host.label
            kind = host.kind
            connected = host.connected
            transport = host.transport
            grantedScope = host.grantedScope
            dialFailure = host.dialFailure
            sessionListReceived = host.sessionListReceived
            servesTranscripts = host.servesTranscripts
        }
    }

    // MARK: Session pages

    /// Where a session page continues: after `session` on `host`, or after the whole of `host` when `session` is nil.
    struct SessionToken: Codable, Equatable {
        var v = 1
        let host: String
        let session: String?

        /// Opaque to callers: URL-safe base64 of the JSON.
        var encoded: String {
            let data = (try? JSONEncoder().encode(self)) ?? Data()
            return data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }

        /// nil for a malformed token, which reads the first page (a token is a position in the sorted view, not a
        /// snapshot, so one issued by another instance still continues at the same place).
        static func decode(_ token: String?) -> SessionToken? {
            guard let token, !token.isEmpty, token.utf8.count <= 4_096 else { return nil }
            var base64 = token
                .replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
            while base64.utf8.count % 4 != 0 { base64 += "=" }
            guard let data = Data(base64Encoded: base64),
                  let decoded = try? JSONDecoder().decode(SessionToken.self, from: data),
                  decoded.v == 1
            else { return nil }
            return decoded
        }
    }

    /// One page of the session view: hosts sorted by device ID, each host's sessions by session ID. A host's projects
    /// ride on the first page it appears on (not on a page that continues inside it). A host with no sessions still
    /// appears, so a caller sees its state. `limit` counts sessions; `maxBytes` counts hosts, projects and sessions.
    static func pageSessions(
        _ served: [HydrangeaNodeViewServedHost], token: String?, limit: Int, maxBytes: Int, hardCap: Int,
        encoder: JSONEncoder
    ) -> (hosts: [HydrangeaNodeViewHostSessions], nextPage: String?, truncated: Bool) {
        let resume = SessionToken.decode(token)
        var pageHosts: [HydrangeaNodeViewHostSessions] = []
        var bytes = 0
        var sessionCount = 0
        var truncated = false
        var stoppedAt: SessionToken?

        hostLoop: for entry in served {
            let deviceID = entry.host.deviceID
            var continuing = false
            if let resume {
                if deviceID < resume.host { continue }
                if deviceID == resume.host {
                    if resume.session == nil { continue }
                    continuing = true
                }
            }
            let projects = continuing ? [] : entry.projects
            var hostBytes = size(of: HostSizing(entry.host), encoder: encoder)
            for project in projects { hostBytes += size(of: project, encoder: encoder) }
            if hostBytes > hardCap {
                // A host entry that cannot be served whole is skipped; the caller narrows by `scope.hosts`.
                truncated = true
                continue
            }
            if !pageHosts.isEmpty, bytes + hostBytes > maxBytes {
                truncated = true
                stoppedAt = pageHosts.last.map { last in
                    SessionToken(host: last.host.deviceID, session: nil)
                }
                break hostLoop
            }
            bytes += hostBytes
            var sessions: [WireSessionSummary] = []
            let candidates = entry.sessions.filter { summary in
                guard continuing, let after = resume?.session else { return true }
                return summary.sessionID.rawValue > after
            }
            for summary in candidates {
                let summaryBytes = size(of: summary, encoder: encoder)
                if summaryBytes > hardCap {
                    truncated = true
                    continue
                }
                let pageHasEntry = !pageHosts.isEmpty || !sessions.isEmpty
                if pageHasEntry, sessionCount >= limit || bytes + summaryBytes > maxBytes {
                    truncated = true
                    pageHosts.append(HydrangeaNodeViewHostSessions(
                        host: entry.host, projects: projects, sessions: sessions))
                    // Continue inside this host after the last session sent; when none of its sessions fit, from its
                    // first session ("" sorts before every ID), its projects already sent.
                    let lastSent = sessions.last?.sessionID.rawValue
                        ?? (continuing ? (resume?.session ?? "") : "")
                    stoppedAt = SessionToken(host: deviceID, session: lastSent)
                    break hostLoop
                }
                sessions.append(summary)
                bytes += summaryBytes
                sessionCount += 1
            }
            pageHosts.append(HydrangeaNodeViewHostSessions(host: entry.host, projects: projects, sessions: sessions))
        }
        return (pageHosts, truncated ? stoppedAt?.encoded : nil, truncated)
    }

    // MARK: Diffs

    /// `diff` whose whole encoded size is at most `maxBytes`: the envelope (`sessionID`, `stat`, `truncated`) is kept
    /// whole, then files are kept in order while each fits (its JSON size plus a comma), then the patch is cut on a
    /// character boundary to what is left, counted as escaped JSON. `truncated` is set when either was cut (and kept
    /// when the host set it). The serving Mac caps the patch but not the file list, so a session that committed a
    /// vendored tree can name tens of thousands of files; without this cut such a reply outgrows the control frame.
    /// Only an envelope that alone exceeds `maxBytes` (a budget of a few dozen bytes) is answered larger, with no files
    /// and no patch.
    static func cutDiff(_ diff: WireSessionDiff, maxBytes: Int, encoder: JSONEncoder) -> WireSessionDiff {
        // `"truncated":false` is the longer of the two, so the envelope is counted with it.
        let envelope = size(
            of: WireSessionDiff(sessionID: diff.sessionID, stat: diff.stat, files: [], patch: "", truncated: false),
            encoder: encoder)
        var budget = maxBytes - envelope
        guard budget >= 0 else {
            return WireSessionDiff(sessionID: diff.sessionID, stat: diff.stat, files: [], patch: "", truncated: true)
        }
        var files: [WireFileDiff] = []
        var filesCut = false
        for file in diff.files {
            let cost = size(of: file, encoder: encoder) + (files.isEmpty ? 0 : 1)
            if cost > budget {
                filesCut = true
                break
            }
            files.append(file)
            budget -= cost
        }
        var patch = diff.patch
        var patchCut = false
        // The envelope already counts the patch's two quotes.
        var patchBytes = escapedSize(of: patch, encoder: encoder)
        if patchBytes > budget {
            patchCut = true
            // Each UTF-8 byte cut removes at least one escaped byte, so cutting the overshoot again converges; a few
            // rounds settle any escaping, and an empty patch always fits.
            var target = min(patch.utf8.count, budget)
            for _ in 0..<8 {
                patch = prefix(of: diff.patch, utf8Bytes: target)
                patchBytes = escapedSize(of: patch, encoder: encoder)
                if patchBytes <= budget { break }
                target = max(0, target - (patchBytes - budget))
            }
            if patchBytes > budget { patch = "" }
        }
        let cut = WireSessionDiff(
            sessionID: diff.sessionID, stat: diff.stat, files: files, patch: patch,
            truncated: diff.truncated || filesCut || patchCut)
        return cut
    }

    /// The JSON size of `string`'s characters as `encoder` escapes them, without the two quotes.
    static func escapedSize(of string: String, encoder: JSONEncoder) -> Int {
        struct Wrapped: Encodable { let p: String }
        // `{"p":""}` is 8 bytes; what is beyond it is the escaped characters.
        return size(of: Wrapped(p: string), encoder: encoder) - 8
    }

    /// The longest prefix of `string` within `utf8Bytes` UTF-8 bytes, cut on a character boundary.
    static func prefix(of string: String, utf8Bytes: Int) -> String {
        guard string.utf8.count > utf8Bytes else { return string }
        var end = string.startIndex
        var count = 0
        for index in string.indices {
            let next = string.index(after: index)
            let width = string.utf8.distance(from: index, to: next)
            if count + width > utf8Bytes { break }
            count += width
            end = next
        }
        return String(string[..<end])
    }

    // MARK: Transcript pages

    /// Up to `limit` buffered events, oldest first, within `maxBytes` (at least one); an event over `hardCap` is
    /// skipped and reported as `missed`. `next` is the seq of the last event returned or skipped.
    static func takeEvents(
        _ events: ArraySlice<HydrangeaNodeViewBufferedEvent>, limit: Int, maxBytes: Int, hardCap: Int
    ) -> (events: [AgentEvent], last: UInt64?, skipped: Bool) {
        var taken: [AgentEvent] = []
        var bytes = 0
        var last: UInt64?
        var skipped = false
        for entry in events {
            if entry.bytes > hardCap {
                if !taken.isEmpty, taken.count >= limit { break }
                skipped = true
                last = entry.event.seq
                continue
            }
            if !taken.isEmpty, taken.count >= limit || bytes + entry.bytes > maxBytes { break }
            taken.append(entry.event)
            bytes += entry.bytes
            last = entry.event.seq
        }
        return (taken, last, skipped)
    }

    /// The tail: the newest events that fit `limit` and `maxBytes` (at least one), returned oldest first.
    static func takeTail(
        _ events: ArraySlice<HydrangeaNodeViewBufferedEvent>, limit: Int, maxBytes: Int, hardCap: Int
    ) -> (events: [AgentEvent], skipped: Bool) {
        var taken: [AgentEvent] = []
        var bytes = 0
        var skipped = false
        for entry in events.reversed() {
            if entry.bytes > hardCap {
                skipped = true
                continue
            }
            if !taken.isEmpty, taken.count >= limit || bytes + entry.bytes > maxBytes { break }
            taken.append(entry.event)
            bytes += entry.bytes
        }
        return (taken.reversed(), skipped)
    }
}

/// One event in a follow's buffer (or a gap fill) with its counted size.
struct HydrangeaNodeViewBufferedEvent: Sendable {
    let event: AgentEvent
    let bytes: Int
}
