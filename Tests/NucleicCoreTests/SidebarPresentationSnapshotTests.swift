import Foundation
import HydrangeaMesh
import HydrangeaProjectionStore
import HydrangeaProtocol
import NucleicProjection
import Testing

@testable import NucleicCore

/// The sidebar's presentation snapshot (`AppStore+SidebarPresentation.swift`): what is in it, what
/// is deliberately not, and that its equality — the gate that decides whether a fold invalidates
/// the sidebar — covers exactly the fields a row draws, selects on or acts on.
///
/// These build rows through the same public initialisers the fold uses and derive through the
/// snapshot's pure initialiser, so they need no store. The store-level half (the assignment count
/// across real publications) is `AppStoreSidebarPresentationPublicationTests`.
@MainActor
@Suite("Sidebar presentation snapshot")
struct SidebarPresentationSnapshotTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let local = "mac-local"

    // MARK: Fixtures

    /// One wire summary with every knob the tests turn. Defaults are a quiet running chat.
    private func wire(
        _ id: String,
        title: String = "chat",
        status: SessionStatus = .running,
        disposition: TurnDisposition? = nil,
        favorite: Bool = false,
        archived: Bool = false,
        pendingApprovals: Int = 0,
        diff: DiffStat? = nil,
        lastSeq: UInt64 = 10,
        updatedAt: Date? = nil,
        lastUserMessageAt: Date? = nil,
        contextInputTokens: Int? = nil,
        parent: String? = nil,
        auto: Bool = false
    ) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: SessionID(rawValue: id), projectID: "p1", projectName: "Demo",
            backend: .claudeCode, status: status, disposition: disposition, title: title,
            branch: "nucleic/x", lastSeq: lastSeq, diffStat: diff,
            pendingApprovalCount: pendingApprovals, favorite: favorite, archived: archived,
            auto: auto, contextInputTokens: contextInputTokens, updatedAt: updatedAt ?? t0,
            lastUserMessageAt: lastUserMessageAt ?? t0,
            workerParentSessionID: parent.map(SessionID.init(rawValue:)),
            workerRootSessionID: parent.map(SessionID.init(rawValue:)), createdAt: t0)
    }

    private func row(
        _ summary: WireSessionSummary, host: String? = nil, hostLabel: String = "Studio",
        overlay: NucleicViewerSessionOverlay? = nil, workerApprovals: Int = 0
    ) -> NucleicSessionRow {
        NucleicSessionRow(
            summary: summary, hostID: host ?? local, hostLabel: hostLabel, localHostID: local,
            overlay: overlay, workerApprovalCount: workerApprovals)
    }

    private func projection(_ rows: [NucleicSessionRow]) -> NucleicProjection {
        NucleicProjection(
            revision: 1, localHostID: local, hosts: [], projects: [], sessionRows: rows,
            workerTrees: [:], supervisorRollups: [:], presentedApprovalsBySession: [:],
            openSessions: [:], updateRequiredEntries: [], diagnostics: [])
    }

    /// The pools the store's bridged reads would hand the snapshot for one project: active
    /// (non-archived, non-worker, `sidebarOrder`) and archived (newest activity first).
    private func snapshot(
        _ rows: [NucleicSessionRow], controlled: Bool = false
    ) -> SidebarPresentationSnapshot {
        let project = ProjectSummary(
            id: ProjectID(rawValue: "p1"), name: "Demo", isNucleicControlled: controlled)
        func summaries(_ rows: [NucleicSessionRow]) -> [NucleicCore.SessionSummary] {
            rows.map { NucleicCore.SessionSummary(row: $0, localHostID: local) }
        }
        let active = rows.filter { !$0.archived && !$0.isWorker }
            .sorted(by: NucleicProjectProjection.sidebarOrder)
        let archived = rows.filter { $0.archived && !$0.isWorker }
            .sorted { $0.updatedAt > $1.updatedAt }
        return SidebarPresentationSnapshot(
            projects: [project],
            pools: { _ in (summaries(active), summaries(archived)) },
            recents: Array(summaries(active).prefix(8)),
            recentCount: active.count,
            projection: projection(rows),
            localHostID: local,
            resolveProject: { _ in project },
            arrivedByResuscitation: { _ in false })
    }

    private func base() -> [NucleicSessionRow] {
        [
            row(wire("a", title: "alpha", lastUserMessageAt: t0.addingTimeInterval(30))),
            row(wire("b", title: "beta", lastUserMessageAt: t0.addingTimeInterval(20))),
            row(wire("c", title: "gamma", archived: true)),
            row(wire("peer", title: "remote", lastUserMessageAt: t0.addingTimeInterval(10)),
                host: "peer-host", hostLabel: "Peer Mac"),
        ]
    }

    private func presentation(_ rows: [NucleicSessionRow], _ id: String) throws
        -> SidebarSessionPresentation
    {
        let snap = snapshot(rows)
        let all = snap.sections.flatMap { $0.active + $0.archived }
        return try #require(all.first { $0.sessionID.rawValue == id })
    }

    // MARK: Prose-only events leave the snapshot alone

    @Test("a prose-only transcript event — lastSeq, updatedAt, context tokens — does not change the snapshot")
    func proseOnlyEventLeavesSnapshotEqual() {
        let before = base()
        var after = before
        after[0] = row(wire(
            "a", title: "alpha", lastSeq: 9_000, updatedAt: t0.addingTimeInterval(3_600),
            lastUserMessageAt: t0.addingTimeInterval(30), contextInputTokens: 123_456))
        after[3] = row(
            wire(
                "peer", title: "remote", lastSeq: 77, updatedAt: t0.addingTimeInterval(900),
                lastUserMessageAt: t0.addingTimeInterval(10), contextInputTokens: 5),
            host: "peer-host", hostLabel: "Peer Mac")

        // The fold output really did advance...
        #expect(before != after)
        #expect(projection(before) != projection(after))
        // ...and the snapshot did not.
        #expect(snapshot(before) == snapshot(after))
    }

    @Test("a streamed turn — hundreds of events — is the same snapshot throughout")
    func streamedTurnKeepsOneSnapshot() {
        let first = snapshot(base())
        for event in 1...200 {
            var rows = base()
            rows[0] = row(wire(
                "a", title: "alpha", lastSeq: UInt64(10 + event),
                updatedAt: t0.addingTimeInterval(Double(event)),
                lastUserMessageAt: t0.addingTimeInterval(30),
                contextInputTokens: 1_000 * event))
            #expect(snapshot(rows) == first)
        }
    }

    // MARK: Meaningful changes do change it

    private func changed(_ mutate: (inout [NucleicSessionRow]) -> Void) -> Bool {
        var rows = base()
        mutate(&rows)
        return snapshot(rows) != snapshot(base())
    }

    @Test("a title change changes the snapshot")
    func titleChange() {
        #expect(changed { $0[0] = row(wire("a", title: "renamed", lastUserMessageAt: t0.addingTimeInterval(30))) })
    }

    @Test("a reorder changes the snapshot")
    func orderChange() {
        // `b` becomes the newest user message: same rows, new order.
        #expect(changed { $0[1] = row(wire("b", title: "beta", lastUserMessageAt: t0.addingTimeInterval(99))) })
        let order = snapshot(base()).sections[0].active.map(\.sessionID.rawValue)
        #expect(order == ["a", "b", "peer"])
    }

    @Test("a favorite toggle changes the snapshot and floats the row")
    func favoriteChange() {
        var rows = base()
        rows[1] = row(wire("b", title: "beta", favorite: true, lastUserMessageAt: t0.addingTimeInterval(20)))
        let snap = snapshot(rows)
        #expect(snap != snapshot(base()))
        #expect(snap.sections[0].active.first?.sessionID.rawValue == "b")
        #expect(snap.sections[0].active.first?.favorite == true)
    }

    @Test("archiving moves a row between pools")
    func archiveChange() {
        var rows = base()
        rows[0] = row(wire("a", title: "alpha", archived: true, lastUserMessageAt: t0.addingTimeInterval(30)))
        let snap = snapshot(rows)
        #expect(snap != snapshot(base()))
        #expect(!snap.sections[0].active.contains { $0.sessionID.rawValue == "a" })
        #expect(snap.sections[0].archived.contains { $0.sessionID.rawValue == "a" })
    }

    @Test("status, approval count, diff stat and worker approvals each change the snapshot")
    func badgeChanges() {
        let lum = t0.addingTimeInterval(30)
        #expect(changed { $0[0] = row(wire("a", title: "alpha", status: .finished, lastUserMessageAt: lum)) })
        #expect(changed { $0[0] = row(wire("a", title: "alpha", pendingApprovals: 1, lastUserMessageAt: lum)) })
        #expect(changed {
            $0[0] = row(wire(
                "a", title: "alpha", diff: DiffStat(filesChanged: 2, added: 5, removed: 1),
                lastUserMessageAt: lum))
        })
        #expect(changed { $0[0] = row(wire("a", title: "alpha", lastUserMessageAt: lum), workerApprovals: 2) })
        #expect(changed { $0[0] = row(wire("a", title: "alpha", lastUserMessageAt: lum, auto: true)) })
    }

    @Test("an unseen completion changes the snapshot")
    func unseenCompletionChange() {
        let lum = t0.addingTimeInterval(30)
        #expect(changed {
            $0[0] = row(
                wire("a", title: "alpha", status: .awaitingInput, disposition: .completed,
                     lastUserMessageAt: lum),
                overlay: NucleicViewerSessionOverlay(unseenCompletion: true))
        })
    }

    @Test("a host-label change on a folded peer row changes the snapshot")
    func hostLabelChange() {
        #expect(changed {
            $0[3] = row(
                wire("peer", title: "remote", lastUserMessageAt: self.t0.addingTimeInterval(10)),
                host: "peer-host", hostLabel: "Renamed Mac")
        })
    }

    @Test("a worker spawning does not add a sidebar row")
    func workersAreNotRows() {
        var rows = base()
        rows.append(row(wire("w1", title: "worker", parent: "a")))
        // Workers are filtered out of both pools by the bridged reads, so the snapshot is equal.
        #expect(snapshot(rows) == snapshot(base()))
    }

    // MARK: Equality covers every rendered field

    /// The documented list. Every stored property of the row is on exactly one side: compared
    /// (the row draws, selects on or acts on it) or carried (handed to the existing row view and
    /// store verbs, never read for what is drawn).
    private static let documentedCompared: Set<String> = [
        "rowID", "sessionID", "hostID", "projectID", "project", "title", "keywords", "status",
        "disposition", "statusLabel", "favorite", "archived", "auto", "isOrchestraActive",
        "diffStat", "movedTo", "arrivedFromDeviceID", "arrivedByResuscitation", "foldedHostLabel",
        "unseenCompletion", "completionAcknowledgedAt", "needsAttention", "blockingApprovalCount",
        "autoShipFailed", "autoShipConflict", "lastEventWasAutoship", "waitingForAccess",
        "hasProjectedRow",
    ]
    private static let documentedCarried: Set<String> = ["summary", "projected"]

    @Test("the row's stored properties are exactly the documented compared + carried lists")
    func storedPropertiesMatchTheDocumentedList() throws {
        let sample = try presentation(base(), "a")
        let stored = Set(Mirror(reflecting: sample).children.compactMap(\.label))
        #expect(stored == Self.documentedCompared.union(Self.documentedCarried))
        #expect(Set(SidebarSessionPresentation.comparedFields) == Self.documentedCompared)
        #expect(Set(SidebarSessionPresentation.carriedFields) == Self.documentedCarried)
        #expect(Self.documentedCompared.isDisjoint(with: Self.documentedCarried))
        // No per-event field leaks into the row under another name.
        for forbidden in ["lastSeq", "updatedAt", "contextInputTokens", "queuedMessage", "events"] {
            #expect(!stored.contains(forbidden), "\(forbidden) must not be in a sidebar row")
        }
    }

    @Test("every compared field participates in ==; the carried values do not")
    func everyComparedFieldChangesEquality() throws {
        let sample = try presentation(base(), "a")
        let mutations: [String: (inout SidebarSessionPresentation) -> Void] = [
            "rowID": { $0.rowID += "x" },
            "sessionID": { $0.sessionID = SessionID(rawValue: "other") },
            "hostID": { $0.hostID = "some-host" },
            "projectID": { $0.projectID = ProjectID(rawValue: "other") },
            "project": { $0.project = ProjectSummary(id: ProjectID(rawValue: "p1"), name: "Other") },
            "title": { $0.title += "x" },
            "keywords": { $0.keywords = "kw" },
            "status": { $0.status = $0.status == .finished ? .running : .finished },
            "disposition": { $0.disposition = .completed },
            "statusLabel": { $0.statusLabel += "x" },
            "favorite": { $0.favorite.toggle() },
            "archived": { $0.archived.toggle() },
            "auto": { $0.auto.toggle() },
            "isOrchestraActive": { $0.isOrchestraActive.toggle() },
            "diffStat": { $0.diffStat = DiffStat(filesChanged: 9, added: 9, removed: 9) },
            "movedTo": { $0.movedTo = MovedDestination(deviceID: "d", deviceName: "n") },
            "arrivedFromDeviceID": { $0.arrivedFromDeviceID = "from" },
            "arrivedByResuscitation": { $0.arrivedByResuscitation.toggle() },
            "foldedHostLabel": { $0.foldedHostLabel = "label" },
            "unseenCompletion": { $0.unseenCompletion.toggle() },
            "completionAcknowledgedAt": { $0.completionAcknowledgedAt = Date(timeIntervalSince1970: 5) },
            "needsAttention": { $0.needsAttention.toggle() },
            "blockingApprovalCount": { $0.blockingApprovalCount += 1 },
            "autoShipFailed": { $0.autoShipFailed.toggle() },
            "autoShipConflict": { $0.autoShipConflict.toggle() },
            "lastEventWasAutoship": { $0.lastEventWasAutoship.toggle() },
            "waitingForAccess": { $0.waitingForAccess = true },
            "hasProjectedRow": { $0.hasProjectedRow.toggle() },
        ]
        // The table covers the documented list exactly — a new compared field fails here until
        // someone writes the mutation that proves `==` reads it.
        #expect(Set(mutations.keys) == Self.documentedCompared)
        for (name, mutate) in mutations {
            var other = sample
            mutate(&other)
            #expect(other != sample, "changing \(name) must change the row")
        }

        // The carried values are not compared: a fresher updatedAt / lastSeq on the carried
        // summary and projected row is the same row.
        var carried = sample
        carried.summary.updatedAt = t0.addingTimeInterval(86_400)
        carried.summary.effort = "max"
        carried.projected = nil
        #expect(carried == sample)
    }

    @Test("the row key compares the row and every live flag the cell draws")
    func rowKeyCoversTheLiveFlags() throws {
        let sample = try presentation(base(), "a")
        func key(
            selected: Bool = false, waiting: Bool = false, project: String? = nil,
            movedTo: String? = nil, arrivedFrom: String? = nil, host: String? = nil
        ) -> SidebarSessionRowKey {
            SidebarSessionRowKey(
                row: sample, isSelected: selected, isWaitingForLock: waiting, projectName: project,
                movedToName: movedTo, arrivedFromName: arrivedFrom, remoteHostName: host)
        }
        let reference = key()
        #expect(key() == reference)
        #expect(key(selected: true) != reference)
        #expect(key(waiting: true) != reference)
        #expect(key(project: "Demo") != reference)
        #expect(key(movedTo: "Studio") != reference)
        #expect(key(arrivedFrom: "Studio") != reference)
        #expect(key(host: "Studio") != reference)
        var renamed = sample
        renamed.title = "different"
        #expect(SidebarSessionRowKey(
            row: renamed, isSelected: false, isWaitingForLock: false, projectName: nil,
            movedToName: nil, arrivedFromName: nil, remoteHostName: nil) != reference)
    }

    // MARK: Derivation is pure over the fold output

    @Test("derivation is a pure function of the fold output")
    func derivationIsPure() {
        let rows = base()
        let first = snapshot(rows)
        for _ in 0..<5 { #expect(snapshot(rows) == first) }
        // Independent of how the rows were ordered on the way in.
        #expect(snapshot(rows.reversed()) == first)
    }

    @Test("origin-qualified ids survive: a moved session's tombstone and live twin stay distinct")
    func originQualifiedIdentity() {
        var rows = base()
        rows.append(row(wire("a", title: "alpha (live twin)"), host: "peer-host"))
        let ids = snapshot(rows).sections[0].active.map(\.rowID)
        #expect(Set(ids).count == ids.count)
        #expect(ids.contains("local-a"))
        #expect(ids.contains("peer-host-a"))
    }

    @Test("the projected row, orchestra gate and project are resolved at derivation")
    func resolvedAtDerivation() throws {
        let sample = try presentation(base(), "a")
        #expect(sample.hasProjectedRow)
        #expect(sample.projected?.sessionID.rawValue == "a")
        #expect(sample.project?.name == "Demo")
        #expect(!sample.isOrchestraActive, "an uncontrolled project never shows the orchestra mark")
        let peer = try presentation(base(), "peer")
        #expect(peer.hostID == "peer-host")
        #expect(peer.foldedHostLabel == "Peer Mac")
    }

    // MARK: Search and collapse over presentation rows

    @Test("omnisearch over presentation rows matches title, keywords and project name")
    func searchParity() throws {
        let sample = try presentation(base(), "a")
        #expect(sample.matches(SearchQuery("")))
        #expect(sample.matches(SearchQuery("alpha")))
        #expect(sample.matches(SearchQuery("ALPHA demo")))
        #expect(!sample.matches(SearchQuery("beta")))
        var keyworded = sample
        keyworded.keywords = "deploy,staging"
        #expect(keyworded.matches(SearchQuery("staging")))

        // And it agrees with the summary-based index the store has always used.
        for query in ["alpha", "demo", "nothing", "gamma"] {
            let rows = snapshot(base()).sections[0].active + snapshot(base()).sections[0].archived
            for item in rows {
                let hay = item.summary.title + " Demo"
                #expect(item.matches(SearchQuery(query)) == SearchQuery(query).matches(hay))
            }
        }
    }

    @Test("collapsed projects keep the same rows whether they read summaries or presentation rows")
    func collapseParity() {
        let now = t0.addingTimeInterval(60 * 60)
        var rows: [NucleicSessionRow] = []
        for index in 0..<8 {
            rows.append(row(
                wire("s\(index)", title: "s\(index)",
                     status: index == 6 ? .running : .awaitingInput,
                     disposition: index == 5 ? .completed : .awaitingInput,
                     lastUserMessageAt: t0.addingTimeInterval(Double(100 - index))),
                overlay: NucleicViewerSessionOverlay(
                    unseenCompletion: index == 5,
                    completionAcknowledgedAt: index == 4 ? now.addingTimeInterval(-10 * 60) : nil)))
        }
        let snap = snapshot(rows)
        let summaries = snap.sections[0].active.map(\.summary)
        let expected = AppStore.sidebarCollapsedRows(summaries, limit: 3, now: now).map(\.id)
        let actual = AppStore.sidebarCollapsedRows(snap.sections[0].active, limit: 3, now: now)
            .map(\.sessionID)
        #expect(actual == expected)
        #expect(actual.count > 3, "the in-flight and unseen rows are protected below the limit")
    }

    // MARK: Recents

    @Test("the recents caption matches the rollup the sidebar has always shown")
    func recentsCaption() {
        func summary(
            _ status: SessionStatus, _ disposition: TurnDisposition? = nil
        ) -> NucleicCore.SessionSummary {
            NucleicCore.SessionSummary(
                row: row(wire(UUID().uuidString, status: status, disposition: disposition)),
                localHostID: local)
        }
        #expect(SidebarPresentationSnapshot.recentsCaption(listed: [], recentCount: 3) == "No recent chats")
        #expect(SidebarPresentationSnapshot.recentsCaption(
            listed: [summary(.running), summary(.provisioning), summary(.awaitingApproval)],
            recentCount: 12) == "12 recent · 2 working · 1 needs you")
        #expect(SidebarPresentationSnapshot.recentsCaption(
            listed: [summary(.awaitingInput, .awaitingInput), summary(.awaitingApproval)],
            recentCount: 2) == "2 recent · 2 need you")
    }

    // MARK: Lookups for the detail view

    @Test("a worker's parent is found by the worker's host; only the parent's identity and title are compared")
    func workerParentLookup() throws {
        let rows = [
            row(wire("root", title: "supervisor")),
            row(wire("w1", title: "worker", parent: "root")),
            row(wire("peer-root", title: "remote supervisor"), host: "peer-host"),
            row(wire("peer-w", title: "remote worker", parent: "peer-root"), host: "peer-host"),
        ]
        let lookups = SidebarProjectionLookups(
            projection: projection(rows), localHostID: local, controlledProjectIDs: [])
        let parent = try #require(lookups.workerParents[
            NucleicProjectionSessionKey(hostID: local, sessionID: SessionID(rawValue: "root"))])
        #expect(parent.summary.title == "supervisor")
        #expect(parent.summary.hostID == nil, "a local parent keeps the local origin marker")
        let remote = try #require(lookups.workerParents[
            NucleicProjectionSessionKey(hostID: "peer-host", sessionID: SessionID(rawValue: "peer-root"))])
        #expect(remote.summary.hostID == "peer-host")
        #expect(lookups.workerParents.count == 2)

        // The parent streaming a turn changes lastSeq/updatedAt/status; the lookups do not move.
        var streamed = rows
        streamed[0] = row(wire(
            "root", title: "supervisor", status: .awaitingApproval, lastSeq: 999,
            updatedAt: t0.addingTimeInterval(500)))
        #expect(SidebarProjectionLookups(
            projection: projection(streamed), localHostID: local, controlledProjectIDs: []) == lookups)
        // Renaming it does.
        streamed[0] = row(wire("root", title: "renamed supervisor"))
        #expect(SidebarProjectionLookups(
            projection: projection(streamed), localHostID: local, controlledProjectIDs: []) != lookups)
    }

    @Test("the controlled-project set is part of the lookups")
    func controlledProjects() {
        let rows = base()
        let none = SidebarProjectionLookups(
            projection: projection(rows), localHostID: local, controlledProjectIDs: [])
        let some = SidebarProjectionLookups(
            projection: projection(rows), localHostID: local,
            controlledProjectIDs: [ProjectID(rawValue: "p1")])
        #expect(none != some)
        #expect(some.controlledProjectIDs.contains(ProjectID(rawValue: "p1")))
    }

    // MARK: Unreachable peers (atlas 2026-10-28)
    //
    // A refused connection read "atlas is offline…" with no reason, and a current build read "Update
    // Nucleic on atlas…" because a dropped peer's cleared metadata was taken for an old one.

    private func refusal(
        attempts: Int, lastAttemptAt: Date, endpoint: String? = "lan 192.168.1.5:43763"
    ) -> PeerDialFailure {
        PeerDialFailure(
            reason: .refused, endpoint: endpoint, errnoCode: ECONNREFUSED, attempts: attempts,
            firstFailureAt: t0.addingTimeInterval(1), lastAttemptAt: lastAttemptAt)
    }

    private func offlineRows(
        _ failures: [String: PeerDialFailure], now: Date
    ) -> [SidebarMeshStatusRow] {
        SidebarMeshStatus.rows(
            pairedMacs: [SidebarMeshStatus.PairedMac(id: "atlas-id", label: "atlas")],
            connected: [], missingSince: ["atlas-id": t0], meshStartedAt: t0, launchedAt: t0,
            now: now, dialFailures: failures
        ).rows
    }

    @Test("an offline row carries why and since when, from the last dial error")
    func offlineRowCarriesTheDialError() throws {
        let now = t0.addingTimeInterval(120)
        let rows = offlineRows(
            ["atlas-id": refusal(attempts: 40, lastAttemptAt: now.addingTimeInterval(-1))],
            now: now)
        let row = try #require(rows.first)
        #expect(row.state == .offline)
        let unreachable = try #require(row.unreachable)
        #expect(unreachable.reason == .refused)
        #expect(unreachable.endpoint == "lan 192.168.1.5:43763")
        #expect(unreachable.since == t0)
        #expect(unreachable.retrying)
        #expect(row.offlineText(formatTime: { _ in "18:05" })
            == "atlas unreachable since 18:05 (connection refused, retrying)")
    }

    @Test("the row's wording follows the reason")
    func offlineWordingFollowsTheReason() throws {
        let now = t0.addingTimeInterval(120)
        for (reason, text) in [
            (PeerDialFailure.Reason.noAddress, "no address, retrying"),
            (.timedOut, "timed out, retrying"),
            (.unreachable, "host unreachable, retrying"),
        ] {
            let failure = PeerDialFailure(
                reason: reason, firstFailureAt: t0, lastAttemptAt: now)
            let row = try #require(offlineRows(["atlas-id": failure], now: now).first)
            #expect(row.offlineText(formatTime: { _ in "18:05" })
                == "atlas unreachable since 18:05 (\(text))")
        }
    }

    @Test("a retry does not change the row: attempts and attempt time are not in its equality")
    func theRowDoesNotChurnAcrossAttempts() {
        let first = offlineRows(
            ["atlas-id": refusal(attempts: 40, lastAttemptAt: t0.addingTimeInterval(120))],
            now: t0.addingTimeInterval(121))
        let next = offlineRows(
            ["atlas-id": refusal(attempts: 41, lastAttemptAt: t0.addingTimeInterval(121.5))],
            now: t0.addingTimeInterval(122))
        #expect(first == next)
        // A different reason is a different row.
        let timedOut = PeerDialFailure(
            reason: .timedOut, endpoint: "lan 192.168.1.5:43763", firstFailureAt: t0.addingTimeInterval(1),
            lastAttemptAt: t0.addingTimeInterval(121))
        #expect(offlineRows(["atlas-id": timedOut], now: t0.addingTimeInterval(121)) != first)
    }

    @Test("no recorded error keeps the plain offline text; the grace window never names one")
    func withoutAFailureTheRowIsUnchanged() throws {
        let plain = try #require(offlineRows([:], now: t0.addingTimeInterval(120)).first)
        #expect(plain.unreachable == nil)
        #expect(plain.offlineText()
            == "atlas is offline — its chats will appear when it reconnects")
        let reconnecting = try #require(offlineRows(
            ["atlas-id": refusal(attempts: 3, lastAttemptAt: t0.addingTimeInterval(5))],
            now: t0.addingTimeInterval(5)).first)
        #expect(reconnecting.state == .reconnecting)
        #expect(reconnecting.unreachable == nil)
    }

    @Test("a last attempt long ago no longer reads as retrying")
    func staleAttemptIsNotRetrying() throws {
        let now = t0.addingTimeInterval(1000)
        let row = try #require(offlineRows(
            ["atlas-id": refusal(attempts: 9, lastAttemptAt: t0.addingTimeInterval(10))],
            now: now).first)
        #expect(row.unreachable?.retrying == false)
        #expect(row.unreachable?.detail == "connection refused")
    }

    @Test("update-required rows come only from entries proven on a live connection")
    func updateRequiredNeedsAProvenConnection() {
        func entry(_ id: String, _ link: HydrangeaProjectionConnectivity) -> NucleicUpdateRequiredEntry {
            NucleicUpdateRequiredEntry(
                hostID: id, hostLabel: id, connectivity: link, reason: .missingProductFacet)
        }
        let projection = NucleicProjection(
            revision: 1, localHostID: local, hosts: [], projects: [], sessionRows: [],
            workerTrees: [:], supervisorRollups: [:], presentedApprovalsBySession: [:],
            openSessions: [:],
            updateRequiredEntries: [
                entry("old-mac", .connected(transport: .lan)),
                entry("atlas", .disconnected),
                entry("studio", .connecting),
            ],
            diagnostics: [])
        let snapshot = SidebarPresentationSnapshot(
            projects: [], pools: { _ in ([], []) }, recents: [], recentCount: 0,
            projection: projection, localHostID: local, resolveProject: { _ in nil },
            arrivedByResuscitation: { _ in false })
        #expect(snapshot.updateRequired.map(\.hostID) == ["old-mac"])
    }
}
