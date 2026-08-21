import Foundation

/// How the Sessions tab orders its projects: by activity, but *stickily*.
///
/// A plain most-recent-first sort is unusable when you're switching between two or three live
/// projects — every message you send swaps the top rows, so the list you're aiming at moves out
/// from under the cursor. The fold here keys on activity while refusing to act on small
/// differences: a project overtakes the one above it only when it is more than `promotionGap`
/// fresher, so two projects you touched within the same hour hold their relative places no matter
/// which one you typed in last. The result is persisted (`AppStore.sidebarProjectOrder`), and each
/// pass starts from that stored order rather than from scratch — which is what stops a promoted
/// project sliding back down the moment the project it passed wakes up again.
///
/// The tail is deliberately *not* activity-ordered: everything quiet for longer than
/// `quietWindow`, plus every project with no chats at all, is one alphabetical block at the
/// bottom. A long tail sorted by months-old timestamps is noise you can't scan; A–Z you can.
///
/// Both entry points are pure. `arrange` is the cheap render-time one (it applies a stored order
/// and never promotes); `promoting` is `arrange` plus the promotion pass, and is the only thing
/// that changes the stored order. Keeping them apart is what lets the view render from the
/// baseline on every frame while the baseline itself advances on a throttle.
public enum SidebarProjectOrder {
    /// How much fresher a project must be to overtake the one above it. An hour comfortably spans
    /// a normal back-and-forth between two projects — both read as "now" against it, so neither
    /// moves — while still letting yesterday's project fall behind today's.
    public static let promotionGap: TimeInterval = 60 * 60

    /// Activity older than this (or none at all) drops a project into the alphabetical tail.
    public static let quietWindow: TimeInterval = 30 * 24 * 60 * 60

    /// The order to render, given the stored baseline: the active head in `order`'s sequence,
    /// then the quiet projects alphabetically.
    ///
    /// A project the baseline doesn't mention — one just added, or one that woke up out of the
    /// quiet tail — is inserted at its strict-recency position in the head rather than appended,
    /// so a project you just started talking to appears where you'd expect it instead of below
    /// everything you haven't touched in a fortnight.
    ///
    /// `activity` maps `ProjectSummary.rowID` to the project's last activity; a missing entry
    /// means no datable activity, which is never recent.
    public static func arrange(
        _ projects: [ProjectSummary], activity: [String: Date], order: [String], now: Date
    ) -> [ProjectSummary] {
        let (head, tail) = split(projects, activity: activity, now: now)
        return placing(head, activity: activity, order: order) + tail
    }

    /// The new stored baseline: `arrange`, then promotions applied.
    ///
    /// Returns `rowID`s rather than summaries because that — not the rendered array — is what gets
    /// persisted. Idempotent: feeding its own output back in changes nothing, which is the
    /// property that makes the order settle instead of oscillating.
    ///
    /// Only the **head** is returned. The tail is derived (it's alphabetical by definition, so
    /// there's nothing to remember), and recording it would actively hurt: a project's rowID
    /// sitting at the bottom of the baseline from its time in the tail would pin it to the bottom
    /// of the *head* on the day it woke up, instead of letting it land by recency where you'd
    /// look for it.
    ///
    /// An empty `activity` against a non-empty `projects` means nothing is known yet rather than
    /// that nothing is active — the sidebar renders before chats finish hydrating at launch — so
    /// the caller's order is handed back untouched. Without that, the first refresh after launch
    /// would flatten a persisted order to nothing a moment before the data needed to rebuild it
    /// arrived. A genuinely quiet app (real timestamps, all older than `quietWindow`) *does*
    /// clear the baseline, which is correct: everything is in the tail, so there's no head order
    /// left to remember.
    public static func promoting(
        _ projects: [ProjectSummary], activity: [String: Date], order: [String], now: Date
    ) -> [String] {
        guard !activity.isEmpty || projects.isEmpty else { return order }
        let (head, _) = split(projects, activity: activity, now: now)
        var ordered = placing(head, activity: activity, order: order).map(\.rowID)
        promote(&ordered, activity: activity)
        return ordered
    }

    // MARK: - Pieces

    /// Recently-active projects (order untouched — the caller sequences them) and the quiet tail,
    /// already sorted by name. Ties in name are broken by `rowID` so the tail is a total order:
    /// two Macs can genuinely hold two distinct projects under one name.
    private static func split(
        _ projects: [ProjectSummary], activity: [String: Date], now: Date
    ) -> (head: [ProjectSummary], tail: [ProjectSummary]) {
        let cutoff = now.addingTimeInterval(-quietWindow)
        var head: [ProjectSummary] = []
        var tail: [ProjectSummary] = []
        for project in projects {
            if let at = activity[project.rowID], at >= cutoff {
                head.append(project)
            } else {
                tail.append(project)
            }
        }
        tail.sort {
            $0.name == $1.name ? $0.rowID < $1.rowID
                : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        return (head, tail)
    }

    /// The head in the baseline's sequence, with any project the baseline doesn't know inserted by
    /// strict recency. Stale entries in `order` (a project since deleted, or a peer's project that
    /// left with it) simply find no match and are skipped.
    private static func placing(
        _ head: [ProjectSummary], activity: [String: Date], order: [String]
    ) -> [ProjectSummary] {
        let byRowID = Dictionary(head.map { ($0.rowID, $0) }, uniquingKeysWith: { a, _ in a })
        var known = order.compactMap { byRowID[$0] }
        let placed = Set(known.map(\.rowID))
        // Newest first, so that when several unknown projects land at once they insert in a
        // sensible order relative to each other as well as to the baseline.
        let unknown = head.filter { !placed.contains($0.rowID) }
            .sorted { at($0, activity) > at($1, activity) }
        for project in unknown {
            let index = known.firstIndex { at($0, activity) < at(project, activity) } ?? known.count
            known.insert(project, at: index)
        }
        return known
    }

    /// Bubble each project up past any neighbor it beats by more than `promotionGap`.
    ///
    /// Adjacent swaps rather than `sorted(by:)` on purpose: "within an hour of each other" is not a
    /// transitive relation (A ties B, B ties C, yet A can beat C), and Swift's sort is undefined —
    /// in practice garbage or a trap — when handed an inconsistent comparator. Passing over
    /// neighbors applies the rule exactly as stated and lets one genuinely stale row sink several
    /// places in a single pass.
    ///
    /// It always converges: a swap only ever reverses the pair it acts on, so each one retires
    /// exactly one out-of-order pair and creates none. That also bounds the *total* swaps by the
    /// pair count, which is the belt-and-braces cap on the pass loop below — a pass either swaps
    /// something or is the last one, so the cap is unreachable in practice (a real sidebar settles
    /// in two or three).
    private static func promote(_ ordered: inout [String], activity: [String: Date]) {
        guard ordered.count > 1 else { return }
        for _ in 0..<(ordered.count * ordered.count) {
            var swapped = false
            for i in 1..<ordered.count {
                let upper = activity[ordered[i - 1]] ?? .distantPast
                let lower = activity[ordered[i]] ?? .distantPast
                if lower.timeIntervalSince(upper) > promotionGap {
                    ordered.swapAt(i - 1, i)
                    swapped = true
                }
            }
            if !swapped { return }
        }
    }

    private static func at(_ project: ProjectSummary, _ activity: [String: Date]) -> Date {
        activity[project.rowID] ?? .distantPast
    }
}
