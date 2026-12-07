import Foundation
import HydrangeaProtocol

// On Linux, URLSession lives in FoundationNetworking and XMLParser in FoundationXML.
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(FoundationXML)
import FoundationXML
#endif

/// A provider whose public status page we watch, plus everything needed to fetch, parse,
/// and filter its feed: the feed URL and envelope (Atom or RSS), the feed's HTML dialect
/// (publishers encode an incident's current state differently), and the components we
/// surface.
///
/// Claude (Atlassian Statuspage) publishes JSON with explicit affected components, OpenAI
/// (incident.io) publishes Atom whose body contains an affected-components list, and xAI publishes
/// RSS. `FeedParser` reads the XML envelopes; the Claude JSON has a small Decodable projection.
/// Component names are still interpreted here because the providers expose product labels rather
/// than a stable cross-provider taxonomy (see `WatchedComponent` and `matchText`).
public enum StatusProvider: String, Sendable, CaseIterable, Identifiable {
    case claude
    case openai
    case xai

    public var id: String { rawValue }

    /// Human label for the provider.
    public var displayName: String {
        switch self {
        case .claude: return "Claude"
        case .openai: return "OpenAI"
        case .xai: return "xAI"
        }
    }

    /// The feed URL (Statuspage JSON for Claude, Atom for OpenAI, RSS for xAI).
    public var feedURL: URL {
        switch self {
        case .claude: return URL(string: "https://status.claude.com/api/v2/incidents.json")!
        case .openai: return URL(string: "https://status.openai.com/feed.atom")!
        case .xai: return URL(string: "https://status.x.ai/feed.xml")!
        }
    }

    /// The components we surface for this provider, each with the regex fragment that decides
    /// whether an incident touches it. Matched case-insensitively on word boundaries (`\b…\b`)
    /// against the incident's match text, so "API" fires on "Codex API" but not "capacity";
    /// `apis?` catches both "API" and "APIs".
    public var watched: [WatchedComponent] {
        switch self {
        case .claude:
            // Model outages are often titled only by SKU, including new families before the app
            // knows their exact model IDs. Do not use a broad `claude` catch-all: status.claude.com
            // also reports Console billing, Office integrations, docs, and claude.ai-only issues.
            return [
                WatchedComponent(name: "Claude Code", pattern: "claude code"),
                WatchedComponent(name: "API", pattern: "claude api|api\\.anthropic\\.com|apis?"),
                WatchedComponent(
                    name: "Models",
                    pattern: "multiple models|many models|all models|opus|sonnet|haiku|fable|mythos"),
            ]
        case .openai:
            return [
                // incident.io calls the local Codex surface simply "CLI" in affected-component
                // lists. Web, cloud, review, and IDE-only incidents are rejected later by the
                // relevance classifier even when their title contains "Codex".
                WatchedComponent(name: "Codex", pattern: "codex|cli"),
                WatchedComponent(name: "APIs", pattern: "codex api|responses|apis?"),
            ]
        case .xai:
            // xAI's build-relevant surface is the developer API (incl. the API Console, which
            // hosts "Grok Build"); "Grok" covers the Grok app. See `matchText`.
            return [
                WatchedComponent(name: "API", pattern: "apis?"),
                WatchedComponent(name: "Grok", pattern: "grok"),
            ]
        }
    }

    /// How this provider stamps an incident's current state into the entry body.
    var dialect: FeedDialect {
        switch self {
        case .claude: return .strongPrefixed   // newest update first, as `<strong>State</strong>`
        case .openai, .xai: return .statusLabeled   // body carries "Status: State"
        }
    }

    /// The text an incident is matched against to decide which watched components it touches.
    /// xAI tags each incident's component in a leading `[Component (region)]`, and its bodies
    /// mention model names like `grok-imagine`, so matching the bracket prefix alone keeps an
    /// API incident from being miscounted as a Grok-app one. Claude/OpenAI carry no such tag,
    /// so they match against the whole title + body.
    func matchText(title: String, body: String) -> String {
        switch self {
        case .xai: return Self.bracketPrefix(title) ?? title
        case .claude, .openai: return title + "\n" + body
        }
    }

    /// The contents of a leading `[...]` tag in a title, or nil if there isn't one.
    private static func bracketPrefix(_ title: String) -> String? {
        guard let open = title.firstIndex(of: "["),
              let close = title.firstIndex(of: "]"), open < close else { return nil }
        return String(title[title.index(after: open)..<close])
    }

    /// The provider that serves a model SKU, via its backend: Claude SKUs (`claude-*`) map to
    /// `.claude`, GPT/Codex SKUs (`gpt-*`, `o3*`, `o4*`, `*codex*`) to `.openai`, and Grok SKUs
    /// (`grok-*`) to `.xai`. Nil for an unrecognized SKU. Lets the status feeds drive model
    /// failover (see `ModelFailover`).
    public static func forModel(_ model: String?) -> StatusProvider? {
        switch BackendID.forModel(model) {
        case .claudeCode: return .claude
        case .codex, .codexExec: return .openai
        case .grok: return .xai
        // The ACP wrapper agents (OpenCode/OpenClaw/Hermes/Cursor) are model-agnostic and have no
        // single public status page, so they drive no status-based failover.
        case .opencode, .openclaw, .hermes, .cursorAgent, .antigravity, .acp: return nil
        case nil: return nil
        }
    }

    /// The provider that serves a backend family: Claude Code → `.claude`, Codex → `.openai`,
    /// Grok → `.xai`. Nil for the ACP wrapper agents, which have no dedicated status feed (so an
    /// error can't refresh "their" provider). Lets an agent error refresh exactly its provider's
    /// status feed even when the run carried no explicit model.
    public static func forBackend(_ backend: BackendID) -> StatusProvider? {
        switch backend {
        case .claudeCode: return .claude
        case .codex, .codexExec: return .openai
        case .grok: return .xai
        case .opencode, .openclaw, .hermes, .cursorAgent, .antigravity, .acp: return nil
        }
    }
}

/// A temporary, status-driven default-model switch: while `original`'s provider is reporting
/// an incident, new chats default to `alternative` on a healthy provider instead. Recorded so
/// the app can restore `original` automatically once its provider recovers (see
/// `AppStore.refreshStatusFeeds`) or let the user switch back early.
public struct ModelFailover: Sendable, Equatable {
    /// The user's preferred default model we switched away from.
    public let original: String
    /// The comparable model on another provider we switched to.
    public let alternative: String

    public init(original: String, alternative: String) {
        self.original = original
        self.alternative = alternative
    }
}

/// A watched service plus the pattern that maps incidents to it.
public struct WatchedComponent: Sendable, Equatable {
    /// Display name, e.g. "Claude API".
    public let name: String
    /// Case-insensitive regex fragment matched on word boundaries against an incident's match
    /// text (see `StatusProvider.matchText`). Defined in-source (trusted), so it's anchored
    /// with `\b…\b` at match time rather than escaped.
    let pattern: String

    public init(name: String, pattern: String) {
        self.name = name
        self.pattern = pattern
    }
}

/// How a feed's body encodes an incident's current state — the only place providers diverge
/// once the envelope is parsed. `strongPrefixed`: the newest update leads with
/// `<strong>State</strong>` (Statuspage). `statusLabeled`: the body carries "Status: State"
/// (incident.io and xAI).
enum FeedDialect { case strongPrefixed, statusLabeled }

/// One incident from a status feed, already mapped to the watched component(s) it affects.
public struct StatusIncident: Sendable, Equatable, Identifiable {
    /// The feed entry's stable id (used to de-dupe / diff across polls).
    public let id: String
    public let title: String
    /// Link to the incident's page, when the feed provides one.
    public let url: URL?
    /// When the incident was last updated (the entry's `<updated>`).
    public let updatedAt: Date?
    /// Current state word as published — "Investigating", "Monitoring", "Resolved", … — or
    /// nil if the body didn't carry one.
    public let state: String?
    /// Whether the incident is closed (its latest state is resolved/completed/postmortem).
    /// Active (`false`) incidents are what the indicator surfaces loudly.
    public let isResolved: Bool
    /// Watched components this incident matched — always non-empty (incidents matching no
    /// watched component are dropped during parsing).
    public let components: [String]
    /// Which Nucleic authentication path the incident can impair. Broad inference/CLI incidents
    /// use `.all`; incidents explicitly scoped to API authentication or subscription/access-token
    /// authentication are narrowed so the router only demotes the path this user actually runs.
    public let audience: StatusIncidentAudience

    public init(
        id: String, title: String, url: URL?, updatedAt: Date?,
        state: String?, isResolved: Bool, components: [String],
        audience: StatusIncidentAudience = .all
    ) {
        self.id = id
        self.title = title
        self.url = url
        self.updatedAt = updatedAt
        self.state = state
        self.isResolved = isResolved
        self.components = components
        self.audience = audience
    }
}

/// Authentication audience inferred from a provider's affected components and incident prose.
/// `subscription` corresponds to Nucleic's OAuth/ChatGPT-login mode; `apiKey` to its direct API-key
/// mode. The distinction matters because both Claude Code and Codex support both paths, while
/// providers regularly report an incident affecting only one of them.
public enum StatusIncidentAudience: String, Sendable, Equatable {
    case all
    case subscription
    case apiKey

    public func includes(_ authMode: ControlAuthMode) -> Bool {
        switch (self, authMode) {
        case (.all, _), (.subscription, .oauth), (.apiKey, .apiKey): return true
        default: return false
        }
    }
}

/// A provider's feed reduced to the incidents that touch its watched components, newest
/// first. An empty `incidents` array means every watched component is operational (no
/// matching incident in the feed's window).
public struct StatusFeed: Sendable, Equatable {
    public let provider: StatusProvider
    /// Watched-component incidents, newest first.
    public let incidents: [StatusIncident]

    public init(provider: StatusProvider, incidents: [StatusIncident]) {
        self.provider = provider
        self.incidents = incidents
    }

    /// Unresolved incidents — the ones worth alerting on.
    public var activeIncidents: [StatusIncident] { incidents.filter { !$0.isResolved } }

    /// Whether any watched component currently has an unresolved incident.
    public var hasActiveIncident: Bool { incidents.contains { !$0.isResolved } }

    /// Unresolved incidents that can affect the selected Nucleic authentication path.
    public func activeIncidents(for authMode: ControlAuthMode) -> [StatusIncident] {
        incidents.filter { !$0.isResolved && $0.audience.includes(authMode) }
    }

    public func hasActiveIncident(for authMode: ControlAuthMode) -> Bool {
        incidents.contains { !$0.isResolved && $0.audience.includes(authMode) }
    }
}

public enum StatusFeedError: Error, Sendable {
    case badResponse
    case http(Int)
    /// The bytes weren't parseable as an Atom/RSS feed.
    case malformed
}

/// Fetches and parses a provider's status feed (Statuspage JSON, Atom, or RSS) into its watched-component
/// incidents. `nonisolated` and stateless: safe to call from the main actor — the network
/// await runs off-main.
public enum StatusFeedFetcher {
    /// Fetch and parse one provider's feed.
    public static func fetch(_ provider: StatusProvider) async throws -> StatusFeed {
        var request = URLRequest(url: provider.feedURL)
        request.timeoutInterval = 15
        request.httpMethod = "GET"
        request.setValue(
            "application/json, application/atom+xml, application/rss+xml, application/xml;q=0.9",
                         forHTTPHeaderField: "Accept")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw StatusFeedError.badResponse }
        guard http.statusCode == 200 else { throw StatusFeedError.http(http.statusCode) }
        return try parse(data, provider: provider)
    }

    /// Parse a provider response into watched-component incidents, newest first. Claude's current
    /// endpoint is Statuspage JSON; accepting its legacy Atom envelope here as well keeps captured
    /// regressions useful and makes a provider-side rollback harmless.
    static func parse(_ data: Data, provider: StatusProvider) throws -> StatusFeed {
        // The 30 s poll re-fetches feeds that are almost always byte-identical to the last poll;
        // `parse` is a pure function of (bytes, provider), so reuse the previous result.
        if let cached = parseCache.result(for: provider, data: data) { return cached }
        let feed = try parseUncached(data, provider: provider)
        parseCache.store(feed, for: provider, data: data)
        return feed
    }

    /// Last successfully parsed body and result per provider (failures are never cached).
    private static let parseCache = ParseCache()

    private final class ParseCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [StatusProvider: (data: Data, feed: StatusFeed)] = [:]

        func result(for provider: StatusProvider, data: Data) -> StatusFeed? {
            lock.lock()
            defer { lock.unlock() }
            guard let entry = entries[provider], entry.data == data else { return nil }
            return entry.feed
        }

        func store(_ feed: StatusFeed, for provider: StatusProvider, data: Data) {
            lock.lock()
            defer { lock.unlock() }
            entries[provider] = (data, feed)
        }
    }

    private static func parseUncached(_ data: Data, provider: StatusProvider) throws -> StatusFeed {
        if provider == .claude,
           data.first(where: { !$0.isASCIIWhitespace }) == 0x7B {
            return try parseClaudeStatuspage(data)
        }

        let entries = try FeedParser.parse(data)
        return makeFeed(
            provider: provider,
            entries: entries.map { entry in
                ParsedIncident(
                    id: entry.id,
                    title: entry.title,
                    url: entry.link,
                    updatedRaw: entry.updatedRaw,
                    state: currentState(of: entry.content, dialect: provider.dialect),
                    body: htmlToText(entry.content),
                    affectedComponents: provider == .openai
                        ? affectedComponents(in: entry.content) : [])
            })
    }

    private static func parseClaudeStatuspage(_ data: Data) throws -> StatusFeed {
        guard let document = try? JSONDecoder().decode(StatuspageDocument.self, from: data) else {
            throw StatusFeedError.malformed
        }
        return makeFeed(
            provider: .claude,
            entries: document.incidents.map { incident in
                ParsedIncident(
                    id: incident.id,
                    title: incident.name,
                    url: URL(string: "https://status.claude.com/incidents/\(incident.id)"),
                    updatedRaw: incident.updatedAt,
                    state: incident.status.capitalized,
                    body: incident.updates.map(\.body).joined(separator: "\n"),
                    affectedComponents: incident.components.map(\.name))
            })
    }

    private static func makeFeed(
        provider: StatusProvider, entries: [ParsedIncident]
    ) -> StatusFeed {
        let matchers = matchersByProvider[provider] ?? []

        var incidents: [StatusIncident] = []
        for entry in entries {
            // Component labels are the strongest evidence, but historical feeds contain gaps and
            // occasional mis-tags. Include title/body as a compatibility fallback, then let the
            // relevance classifier reject explicit non-inference products and negative statements.
            let prose = provider.matchText(title: entry.title, body: entry.body)
            let corpus = entry.affectedComponents.joined(separator: "\n") + "\n" + prose
            let matched = matchers.compactMap { matcher -> String? in
                matches(matcher.regex, corpus) ? matcher.name : nil
            }
            guard !matched.isEmpty else { continue }   // no watched component — skip
            guard let audience = IncidentRelevance.audience(
                provider: provider,
                title: entry.title,
                body: entry.body,
                affectedComponents: entry.affectedComponents,
                matchedComponents: matched)
            else { continue }

            let state = entry.state
            incidents.append(StatusIncident(
                id: entry.id,
                title: entry.title,
                url: entry.link,
                updatedAt: parseDate(entry.updatedRaw),
                state: state,
                isResolved: isResolvedState(state),
                components: matched,
                audience: audience))
        }
        incidents.sort { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
        return StatusFeed(provider: provider, incidents: incidents)
    }

    // MARK: - Helpers

    // Compiled regexes, built once (CPU samples showed `NSRegularExpression.init` per parse).
    // `NSRegularExpression` is immutable and safe to match from multiple threads;
    // `nonisolated(unsafe)` only silences the conservative Sendable check, as for the date
    // formatters below.

    /// One boundary-anchored, case-insensitive matcher per watched component, per provider.
    private nonisolated(unsafe) static let matchersByProvider:
        [StatusProvider: [(name: String, regex: NSRegularExpression)]] = {
        var table: [StatusProvider: [(name: String, regex: NSRegularExpression)]] = [:]
        for provider in StatusProvider.allCases {
            table[provider] = provider.watched.compactMap { comp in
                guard let re = try? NSRegularExpression(
                    pattern: "\\b(?:\(comp.pattern))\\b", options: [.caseInsensitive])
                else { return nil }
                return (comp.name, re)
            }
        }
        return table
    }()
    private nonisolated(unsafe) static let statusLabeledRegex = try? NSRegularExpression(
        pattern: "Status:\\s*([A-Za-z][A-Za-z ]*?)\\s*(?:<|$)",
        options: [.caseInsensitive, .dotMatchesLineSeparators])
    private nonisolated(unsafe) static let strongPrefixedRegex = try? NSRegularExpression(
        pattern: "<strong>\\s*([^<]+?)\\s*</strong>",
        options: [.caseInsensitive, .dotMatchesLineSeparators])
    private nonisolated(unsafe) static let affectedItemRegex = try? NSRegularExpression(
        pattern: "<li>\\s*([^<]+?)\\s*</li>", options: [.caseInsensitive])
    private nonisolated(unsafe) static let htmlTagRegex = try? NSRegularExpression(
        pattern: "<[^>]+>", options: [])
    private nonisolated(unsafe) static let whitespaceRunRegex = try? NSRegularExpression(
        pattern: "\\s+", options: [])
    private nonisolated(unsafe) static let trailingParenRegex = try? NSRegularExpression(
        pattern: "\\s*\\([^()]+\\)\\s*$", options: [])

    /// `replacingOccurrences(of:with:options: .regularExpression)` using a precompiled regex;
    /// `template` is a plain string with no `$` or backslash references.
    private static func replacing(
        _ regex: NSRegularExpression?, in text: String, with template: String
    ) -> String {
        guard let regex else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(
            in: text, options: [], range: range, withTemplate: template)
    }

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    /// The incident's current (latest) state word.
    ///   • `strongPrefixed` (Statuspage) lists updates newest-first, each
    ///     `<strong>State</strong> - …`, so the first `<strong>` is the live state.
    ///   • `statusLabeled` (incident.io, xAI) labels the body with "Status: State"
    ///     (`<b>Status: Resolved</b>` / `<h3>Status: RESOLVED</h3>`).
    private static func currentState(of contentHTML: String, dialect: FeedDialect) -> String? {
        switch dialect {
        case .statusLabeled:
            return firstCapture(in: contentHTML, regex: statusLabeledRegex)
        case .strongPrefixed:
            return firstCapture(in: contentHTML, regex: strongPrefixedRegex)
        }
    }

    /// Whether a state word means the incident is closed. Anything else (Investigating,
    /// Identified, Monitoring, Update, …) — or an unparseable/absent state — is treated as
    /// active, so we'd rather over-surface than silently hide an ongoing incident.
    private static func isResolvedState(_ state: String?) -> Bool {
        guard let s = state?.lowercased() else { return false }
        return s == "resolved" || s == "completed" || s == "postmortem"
    }

    /// First capture group of `pattern` in `text`, trimmed, or nil.
    private static func firstCapture(in text: String, regex: NSRegularExpression?) -> String? {
        guard let re = regex else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let m = re.firstMatch(in: text, options: [], range: range), m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Strip HTML tags and decode the handful of entities these feeds use, collapsing
    /// whitespace — enough to match component names against the body prose.
    private static func htmlToText(_ html: String) -> String {
        var s = replacing(htmlTagRegex, in: html, with: " ")
        let entities = [
            "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"",
            "&#39;": "'", "&apos;": "'", "&nbsp;": " ",
        ]
        for (entity, char) in entities { s = s.replacingOccurrences(of: entity, with: char) }
        s = replacing(whitespaceRunRegex, in: s, with: " ")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// incident.io's Atom body has a stable `<b>Affected components</b><ul><li>…` section.
    /// Preserve the names (dropping the parenthesized live status) so relevance is based on the
    /// provider's declared surface, not incidental words elsewhere in an update.
    private static func affectedComponents(in html: String) -> [String] {
        guard let heading = html.range(
            of: "Affected components", options: [.caseInsensitive]),
            let listEnd = html.range(
                of: "</ul>", options: [.caseInsensitive], range: heading.upperBound..<html.endIndex)
        else { return [] }
        let section = String(html[heading.upperBound..<listEnd.upperBound])
        guard let regex = affectedItemRegex else { return [] }
        let range = NSRange(section.startIndex..., in: section)
        return regex.matches(in: section, range: range).compactMap { match in
            guard let capture = Range(match.range(at: 1), in: section) else { return nil }
            return replacing(trailingParenRegex, in: String(section[capture]), with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// Parse a feed timestamp. Atom uses ISO-8601 — Statuspage stamps whole seconds (`…23Z`),
    /// incident.io adds milliseconds (`…27.053Z`); RSS (xAI) uses RFC-822
    /// (`Wed, 17 Jun 2026 12:13:15 GMT`). Try each in turn.
    // Shared parsers, built once. Formatter construction dominated an entire cooperative-pool
    // thread when these were allocated per call (hang-report 2026-07-26: 86% of samples in
    // `parseDate` formatter init). Both classes are documented thread-safe on macOS (10.9+ for
    // `DateFormatter`); they are configured here and never mutated again, so the shared use is
    // sound — `nonisolated(unsafe)` only silences the conservative Sendable check.
    private nonisolated(unsafe) static let isoWithFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private nonisolated(unsafe) static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    // RFC-822 for RSS `pubDate`. POSIX locale so the English month/day names parse
    // regardless of the user's locale; `d`/`zzz` tolerate both "7"/"17" days and
    // "GMT"/"+0000" zones.
    private nonisolated(unsafe) static let rfc822: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE, d MMM yyyy HH:mm:ss zzz"
        return f
    }()

    private static func parseDate(_ string: String) -> Date? {
        guard !string.isEmpty else { return nil }
        if let date = isoWithFraction.date(from: string) { return date }
        if let date = isoPlain.date(from: string) { return date }
        return rfc822.date(from: string)
    }
}

private extension UInt8 {
    var isASCIIWhitespace: Bool { self == 9 || self == 10 || self == 13 || self == 32 }
}

private struct ParsedIncident {
    let id: String
    let title: String
    let url: URL?
    let updatedRaw: String
    let state: String?
    let body: String
    let affectedComponents: [String]

    var link: URL? { url }
}

private struct StatuspageDocument: Decodable {
    let incidents: [Incident]

    struct Incident: Decodable {
        let id: String
        let name: String
        let status: String
        let updatedAt: String
        let updates: [Update]
        let components: [Component]

        enum CodingKeys: String, CodingKey {
            case id, name, status, components
            case updatedAt = "updated_at"
            case updates = "incident_updates"
        }
    }

    struct Update: Decodable { let body: String }
    struct Component: Decodable { let name: String }
}

/// Deterministic semantic filter derived from the providers' historical incident vocabulary.
/// Public status pages mix inference with billing/admin consoles, private deployments, web/cloud
/// products, integrations, and review services. Only an incident that can stop a local Nucleic
/// agent reaches the router; explicit auth wording narrows it to the user's selected path.
private enum IncidentRelevance {
    static func audience(
        provider: StatusProvider,
        title: String,
        body: String,
        affectedComponents: [String],
        matchedComponents: [String]
    ) -> StatusIncidentAudience? {
        let text = ([title, body] + affectedComponents).joined(separator: "\n").lowercased()
        switch provider {
        case .claude:
            return claudeAudience(text, affectedComponents: affectedComponents)
        case .openai:
            return openAIAudience(
                text, affectedComponents: affectedComponents, matchedComponents: matchedComponents)
        case .xai:
            return .all
        }
    }

    private static func claudeAudience(
        _ text: String, affectedComponents: [String]
    ) -> StatusIncidentAudience? {
        // Console commerce can produce API-looking error prose without impairing inference for
        // funded accounts. Likewise, a provider explicitly saying core inference/API is healthy is
        // stronger evidence than a broad component tag left attached to the incident.
        if containsAny(text, [
            "credit purchase", "purchased credits", "buying credits", "invoice", "billing",
            "model picker",
            "status.claude.com",
            "core inference and the api are not impacted",
            "core inference is not impacted",
            "core functionality is not affected",
        ]) { return nil }

        let modelInference = containsAny(text, [
            "requests to claude", "requests to multiple models", "requests to some claude models",
            "elevated errors for multiple models", "elevated errors across many models",
            "elevated errors across all models", "opus", "sonnet", "haiku", "fable", "mythos",
        ])
        // Claude Code's status component also covers its hosted web/mobile/review products and
        // Desktop's picker. Those surfaces do not run through Nucleic's local CLI.
        if !modelInference,
           containsAny(text, [
               "claude code on the web", "claude code web", "web sessions", "code review",
               "claude code mobile", "cowork remote",
           ]) { return nil }

        if containsAny(text, ["api key authentication", "api-key authentication", "api keys"]) {
            return .apiKey
        }
        if containsAny(text, [
            "subscription for claude code", "subscriptions for claude code",
            "claude code with subscription", "logging in via subscriptions",
        ]) { return .subscription }

        // Claude's Statuspage separates direct API traffic from Claude Code. A direct-API-only
        // incident cannot impair a subscription-backed local CLI session, while a generic CLI
        // incident remains relevant to both modes because Claude Code itself supports either.
        let declared = affectedComponents.map { $0.lowercased() }
        let hasClaudeCode = declared.contains { $0.contains("claude code") }
        let hasClaudeAPI = declared.contains {
            $0.contains("claude api") || $0.contains("api.anthropic.com")
        }
        if hasClaudeAPI && !hasClaudeCode { return .apiKey }
        if affectedComponents.isEmpty,
           text.contains("claude api"), !text.contains("claude code") {
            return .apiKey
        }
        return .all
    }

    private static func openAIAudience(
        _ text: String,
        affectedComponents: [String],
        matchedComponents: [String]
    ) -> StatusIncidentAudience? {
        // Nucleic has no FedRAMP/private-tenant execution mode. Treating those incidents as global
        // made every ordinary Codex account look unhealthy despite the provider's explicit scope.
        if containsAny(text, ["fedramp", "government workspace", "government workspaces"]) {
            return nil
        }

        let declared = affectedComponents.map { $0.lowercased() }
        let hasLocalCLI = declared.contains { $0 == "cli" }
        let hasAPI = declared.contains {
            $0 == "responses" || $0 == "api" || $0 == "apis" || $0 == "codex api"
        }
        if !hasLocalCLI, !hasAPI,
           containsAny(text, [
               "codex cloud", "cloud tasks", "codex web", "codex review",
               "codex code review", "codex in chatgpt desktop", "vs code extension",
           ]) { return nil }

        if containsAny(text, [
            "api authentication", "api key authentication", "api-key authentication",
            "with api authentication", "api orgs", "api organizations",
        ]) { return .apiKey }
        if containsAny(text, [
            "access token with codex", "codex access token", "sign in with chatgpt",
            "chatgpt authentication",
        ]) { return .subscription }

        // Responses/API-only incidents affect Codex's usage-based path, while an incident naming
        // local Codex/CLI remains relevant to both auth methods unless the provider narrows it.
        if matchedComponents == ["APIs"] || (hasAPI && !hasLocalCLI && !text.contains("codex")) {
            return .apiKey
        }
        return .all
    }

    private static func containsAny(_ text: String, _ needles: [String]) -> Bool {
        needles.contains { text.contains($0) }
    }
}

// MARK: - Feed envelope parsing

/// A raw feed entry, before provider-specific interpretation. Dates are kept as the raw
/// string so all date handling lives in one place (`StatusFeedFetcher.parseDate`).
struct FeedEntry {
    var id = ""
    var title = ""
    var link: URL?
    var updatedRaw = ""
    /// The entry body HTML (Atom `<content>`/`<summary>` or RSS `<description>`).
    var content = ""
}

/// Parses an Atom **or** RSS feed into raw entries using Foundation's event-driven `XMLParser`
/// — no third-party XML dependency (the package is Foundation-only). Recognizes both
/// vocabularies: Atom `<entry>`/`<id>`/`<updated>`/`<content>` and RSS
/// `<item>`/`<guid>`/`<pubDate>`/`<description>`. Bodies arrive as decoded markup whether the
/// feed entity-escapes them (Statuspage) or wraps them in CDATA (incident.io, xAI).
final class FeedParser: NSObject, XMLParserDelegate {
    static func parse(_ data: Data) throws -> [FeedEntry] {
        let parser = XMLParser(data: data)
        let delegate = FeedParser()
        parser.delegate = delegate
        guard parser.parse() else { throw StatusFeedError.malformed }
        return delegate.entries
    }

    private var entries: [FeedEntry] = []
    /// The entry being built; nil outside an `<entry>`/`<item>`, which is how feed/channel-level
    /// `<id>`/`<title>`/`<link>` (and the same tags before the first entry) are ignored.
    private var current: FeedEntry?
    private var buffer = ""
    /// Atom `<summary>` body, used only when an entry has no `<content>`.
    private var summary = ""

    func parser(
        _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
        qualifiedName qName: String?, attributes: [String: String]
    ) {
        switch elementName {
        case "entry", "item":
            current = FeedEntry()
            summary = ""
        case "link":
            // Atom links carry the URL in an href attribute (take rel="alternate" / a bare
            // href, skip rel="self"). RSS links carry it as text — handled on element end.
            guard current != nil, current?.link == nil,
                  let href = attributes["href"], !href.isEmpty else { break }
            let rel = attributes["rel"]
            if rel == nil || rel == "alternate" { current?.link = URL(string: href) }
        default:
            break
        }
        buffer = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        buffer += string
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let string = String(data: CDATABlock, encoding: .utf8) { buffer += string }
    }

    func parser(
        _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        defer { buffer = "" }
        guard current != nil else { return }   // ignore everything outside an entry/item
        let text = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "id", "guid": current?.id = text             // Atom id / RSS guid
        case "title": current?.title = text
        case "updated", "pubDate": current?.updatedRaw = text   // Atom updated / RSS pubDate
        case "content", "description": current?.content = text  // Atom content / RSS description
        case "summary": summary = text
        case "link":
            // RSS: the URL is the element's text. (Atom set it from href on element start.)
            if current?.link == nil, !text.isEmpty { current?.link = URL(string: text) }
        case "entry", "item":
            if var entry = current {
                if entry.content.isEmpty { entry.content = summary }
                if !entry.id.isEmpty { entries.append(entry) }
            }
            current = nil
        default:
            break
        }
    }
}
