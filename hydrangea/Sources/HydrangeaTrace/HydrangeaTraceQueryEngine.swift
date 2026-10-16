import Foundation
import HydrangeaProtocol

/// The pure half of the query surface (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §4.1): filters,
/// paging, the `gaps` a page carries and the per-environment coverage fold, all over a session's
/// events in `(generation, seq)` order. The node supplies the events (its sealed chain plus the
/// open tail) and a replica answers from the same code.
///
/// **Filter semantics.** Every nil (or empty) filter matches everything; the rest all must hold.
/// - `turns`: the event's turn lies in the range. An event with no turn never matches.
/// - `step`: the event is charged to the step (its index, or its `overlaps`) in that turn.
/// - `fromMs`/`toMs`: `atMs` within the inclusive window.
/// - `kinds`: the body `type` is listed (unknown kinds match by their `type` string).
/// - `verdicts`: the event carries one of the listed verdicts. An event with no verdict never
///   matches.
/// - `environments`: the attributed environment id.
/// - `roles`: the process role; an event with no process is `unknown`.
/// - `pathPrefix`: componentwise prefix of `fileWrite.path`, `credentialRead.path`,
///   `processExec.path` or `shellCommand.cwd`; an event with none of those never matches.
/// - `fileScopes` and `networkScopes` *select*: when either is set, only `fileWrite`/
///   `networkConnect` events whose scope is listed match (the other kind, if its filter is nil, is
///   excluded). Combine with `kinds` to narrow further.
/// - `text`: case-insensitive substring of a command's argv, a path, or a hostname/address.
public struct HydrangeaTraceQueryEngine: Sendable {
    public init() {}

    // MARK: Order

    /// `events` in `(generation, seq)` order (stable; the input is returned as is when already
    /// ordered). A legacy import is sealed after the live events it predates, so chain order alone
    /// is not cursor order.
    public static func ordered(_ events: [HydrangeaTraceEvent]) -> [HydrangeaTraceEvent] {
        var previous: HydrangeaTraceCursor?
        var sorted = true
        for event in events {
            if let previous, event.cursor < previous { sorted = false; break }
            previous = event.cursor
        }
        return sorted ? events : events.sorted { $0.cursor < $1.cursor }
    }

    // MARK: Matching

    public func matches(_ query: HydrangeaTraceQuery, _ event: HydrangeaTraceEvent) -> Bool {
        if let turns = query.turns {
            guard let turn = event.attribution.turn, turns.contains(turn) else { return false }
        }
        if let step = query.step {
            guard event.attribution.turn == step.turn, event.attribution.step.charges(step.index)
            else { return false }
        }
        if let from = query.fromMs, event.atMs < from { return false }
        if let to = query.toMs, event.atMs > to { return false }
        if let kinds = query.kinds, !kinds.isEmpty, !kinds.contains(event.body.type) { return false }
        if let verdicts = query.verdicts, !verdicts.isEmpty {
            guard let verdict = event.attribution.verdict, verdicts.contains(verdict.rawValue)
            else { return false }
        }
        if let environments = query.environments, !environments.isEmpty,
            !environments.contains(event.attribution.environment.id)
        {
            return false
        }
        if let roles = query.roles, !roles.isEmpty {
            let role = event.attribution.process?.role.rawValue
                ?? HydrangeaTraceProcess.Role.unknown.rawValue
            guard roles.contains(role) else { return false }
        }
        if let prefix = query.pathPrefix, !prefix.isEmpty {
            guard let path = Self.path(of: event.body), Self.hasPrefix(path, prefix) else {
                return false
            }
        }
        let fileScopes = query.fileScopes.flatMap { $0.isEmpty ? nil : $0 }
        let networkScopes = query.networkScopes.flatMap { $0.isEmpty ? nil : $0 }
        if fileScopes != nil || networkScopes != nil {
            switch event.body {
            case .fileWrite(let write):
                guard let fileScopes, fileScopes.contains(write.scope.rawValue) else { return false }
            case .networkConnect(let connect):
                guard let networkScopes, networkScopes.contains(connect.scope.rawValue) else {
                    return false
                }
            default:
                return false
            }
        }
        if let text = query.text, !text.isEmpty, !Self.contains(event.body, text) { return false }
        return true
    }

    /// The path a `pathPrefix` filter matches against.
    static func path(of body: HydrangeaTraceBody) -> String? {
        switch body {
        case .fileWrite(let write): write.path
        case .credentialRead(let read): read.path
        case .processExec(let exec): exec.path
        case .shellCommand(let command): command.cwd
        default: nil
        }
    }

    /// Whether `prefix` names `path` or one of its ancestors, component by component (`/wt/a` is
    /// not under `/wt/ab`).
    static func hasPrefix(_ path: String, _ prefix: String) -> Bool {
        let want = prefix.split(separator: "/", omittingEmptySubsequences: true)
        let have = path.split(separator: "/", omittingEmptySubsequences: true)
        guard want.count <= have.count else { return false }
        return zip(want, have).allSatisfy { $0 == $1 }
    }

    private static func contains(_ body: HydrangeaTraceBody, _ text: String) -> Bool {
        func hit(_ value: String?) -> Bool {
            value?.range(of: text, options: [.caseInsensitive, .literal]) != nil
        }
        switch body {
        case .shellCommand(let command):
            return hit(command.argv.joined(separator: " ")) || hit(command.cwd)
        case .shellActivity(let activity):
            return hit(activity.target) || hit(activity.to) || hit(activity.from)
        case .processExec(let exec): return hit(exec.path) || hit(exec.comm)
        case .fileWrite(let write): return hit(write.path)
        case .credentialRead(let read): return hit(read.path) || hit(read.label)
        case .networkConnect(let connect):
            return hit(connect.hostname) || hit(connect.address)
                || (connect.candidates ?? []).contains(where: { hit($0) })
        case .nameResolution(let resolution):
            return hit(resolution.qname) || resolution.answers.contains(where: { hit($0) })
        default: return false
        }
    }

    // MARK: Paging

    /// One page of `query` over `events` (any order; sorted here). `nextCursor` is the last event
    /// returned when more match beyond the limit, so a caller pages by passing it back as `after`.
    /// Because the cursor is an event's `(generation, seq)`, a page boundary survives seals, a
    /// compaction and new events arriving at the tail.
    public func page(
        _ events: [HydrangeaTraceEvent], query: HydrangeaTraceQuery
    ) -> HydrangeaTracePage {
        let all = Self.ordered(events)
        let ascending = query.order == .ascending
        var matched: [HydrangeaTraceEvent] = []
        var more = false
        let source: AnySequence<HydrangeaTraceEvent> =
            ascending ? AnySequence(all) : AnySequence(all.reversed())
        for event in source {
            if let after = query.after {
                if ascending ? event.cursor <= after : event.cursor >= after { continue }
            }
            guard matches(query, event) else { continue }
            if matched.count == query.limit { more = true; break }
            matched.append(event)
        }
        let gaps = gapsIntersecting(matched, in: all)
        return HydrangeaTracePage(
            events: matched, nextCursor: more ? matched.last?.cursor : nil, gaps: gaps)
    }

    /// The gap events that fall inside the page's cursor span, or whose stated time range overlaps
    /// the page's time span, whether or not the filter matched them.
    func gapsIntersecting(
        _ page: [HydrangeaTraceEvent], in all: [HydrangeaTraceEvent]
    ) -> [HydrangeaTraceEvent] {
        guard let first = page.map(\.cursor).min(), let last = page.map(\.cursor).max(),
            let from = page.map(\.atMs).min(), let to = page.map(\.atMs).max()
        else { return [] }
        return all.filter { event in
            guard case .gap(let gap) = event.body else { return false }
            if event.cursor >= first && event.cursor <= last { return true }
            let gapFrom = gap.fromMs ?? event.atMs
            let gapTo = gap.toMs ?? event.atMs
            return gapFrom <= to && gapTo >= from
        }
    }

    // MARK: Coverage

    /// Each environment's newest declared coverage and when it took effect (the `atMs` of the
    /// `environment` event that last changed it), sorted by environment id. An environment with no
    /// `environment` event is not listed.
    public func coverage(
        _ events: [HydrangeaTraceEvent]
    ) -> [HydrangeaTraceEnvironmentCoverage] {
        var byID: [String: HydrangeaTraceEnvironmentCoverage] = [:]
        for event in Self.ordered(events) {
            guard case .environment(let environment) = event.body else { continue }
            let id = environment.environment.id
            if let held = byID[id], held.coverage == environment.coverage { continue }
            byID[id] = HydrangeaTraceEnvironmentCoverage(
                environment: environment.environment, coverage: environment.coverage,
                sinceMs: event.atMs)
        }
        return byID.values.sorted { $0.environment.id < $1.environment.id }
    }
}
