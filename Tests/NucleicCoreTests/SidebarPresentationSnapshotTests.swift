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

// MARK: - Pools grouped once, archived rows on demand

/// This file imports `HydrangeaProtocol`, whose wire `SessionSummary` shares the name.
private typealias SessionSummary = NucleicCore.SessionSummary

/// `SidebarPoolIndex` against a copy of the pool algorithm it replaced.
///
/// The old derive built each project's pool from the whole projection (`sessionPool(of:)`), sorted
/// whole `SessionSummary` values, and did it twice a project; the oracle below is that algorithm,
/// kept verbatim as the definition of "the same output".
@MainActor
@Suite("Sidebar pools grouped once")
struct SidebarPoolGroupingTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let local = "mac-local"

    private func wire(
        _ id: String, project: String, name: String, index i: Int, archived: Bool,
        favorite: Bool, worker: Bool
    ) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: SessionID(rawValue: id), projectID: project, projectName: name,
            backend: .claudeCode, status: .running, title: "chat \(id)",
            branch: "nucleic/x", lastSeq: UInt64(i), diffStat: nil, favorite: favorite,
            archived: archived,
            updatedAt: t0.addingTimeInterval(Double((i * 104_729) % 20_011)),
            // Every sort key is unique across the fixture, so order never depends on a tie.
            lastUserMessageAt: i % 4 == 0 ? nil : t0.addingTimeInterval(Double((i * 7_919) % 10_007)),
            workerParentSessionID: worker ? SessionID(rawValue: "s0") : nil,
            workerRootSessionID: worker ? SessionID(rawValue: "s0") : nil,
            createdAt: t0.addingTimeInterval(Double(i) * 3 + 0.5))
    }

    private struct Fixture {
        var rows: [NucleicSessionRow] = []
        var projects: [ProjectSummary] = []
        var cloud: [SessionSummary] = []
    }

    /// 1,000 rows over this Mac and two peers: six local projects, peer chats that fold under them
    /// by id or by name, two peer-only projects, workers, favorites, ~70% archived, duplicated
    /// session ids across peers, and cloud-runner summaries on the first project.
    private func fixture(count: Int = 1_000) -> Fixture {
        var f = Fixture()
        let localIDs = (0..<6).map { ProjectID(rawValue: "L\($0)") }
        for (offset, id) in localIDs.enumerated() {
            f.projects.append(ProjectSummary(id: id, name: "Project \(offset)"))
        }
        for k in 0..<2 {
            f.projects.append(ProjectSummary(
                id: ProjectID(rawValue: "R\(k)"), name: "Remote \(k)", hostID: "peer-1",
                hostLabel: "Peer 1"))
        }
        func add(_ summary: WireSessionSummary, host: String) {
            f.rows.append(NucleicSessionRow(
                summary: summary, hostID: host, hostLabel: host, localHostID: local,
                overlay: nil, workerApprovalCount: 0))
        }
        for i in 0..<count {
            let archived = i % 10 < 7
            let favorite = i % 17 == 0
            let worker = i != 0 && i % 23 == 0
            let id = "s\(i)"
            switch i % 5 {
            case 0, 1:
                add(wire(id, project: "L\(i % 6)", name: "Project \(i % 6)", index: i,
                         archived: archived, favorite: favorite, worker: worker), host: local)
            case 2:   // a peer's chat on a project it names like ours: folds by id
                add(wire(id, project: "L\(i % 6)", name: "Project \(i % 6)", index: i,
                         archived: archived, favorite: favorite, worker: worker), host: "peer-1")
            case 3:   // ...and by name only, under the peer's own project id
                add(wire(id, project: "px\(i % 6)", name: "project \(i % 6)", index: i,
                         archived: archived, favorite: favorite, worker: worker), host: "peer-2")
            default:  // a project this Mac does not hold
                add(wire(id, project: "R\(i % 2)", name: "Remote \(i % 2)", index: i,
                         archived: archived, favorite: favorite, worker: worker), host: "peer-1")
            }
        }
        // One session id on two peers (the later origin wins), and on this Mac and a peer (both
        // stay: only the folded side is deduped).
        for k in 0..<5 {
            add(wire("dup\(k)", project: "L1", name: "Project 1", index: count + 2 * k,
                     archived: k % 2 == 0, favorite: false, worker: false), host: "peer-1")
            add(wire("dup\(k)", project: "L1", name: "Project 1", index: count + 2 * k + 1,
                     archived: false, favorite: false, worker: false), host: "peer-2")
        }
        add(wire("both", project: "L2", name: "Project 2", index: count + 20, archived: false,
                 favorite: false, worker: false), host: local)
        add(wire("both", project: "L2", name: "Project 2", index: count + 21, archived: false,
                 favorite: false, worker: false), host: "peer-2")
        // Cloud-runner summaries offered to every local project; "s7" shares an id with a peer chat
        // folding under L1, which wins there.
        for (k, id) in ["cloud0", "cloud1", "s7"].enumerated() {
            var summary = SessionSummary(
                row: NucleicSessionRow(
                    summary: wire(id, project: "L0", name: "Project 0", index: count + 30 + k,
                                  archived: false, favorite: false, worker: false),
                    hostID: "runner", hostLabel: "Runner", localHostID: local, overlay: nil,
                    workerApprovalCount: 0),
                localHostID: local)
            summary.foldedHostLabel = "Runner"
            f.cloud.append(summary)
        }
        return f
    }

    /// `AppStore.localProjectID(forPeerProject:on:named:)`, reduced to this fixture's naming.
    private func localProject(_ row: NucleicSessionRow) -> ProjectID? {
        if row.projectID.rawValue.hasPrefix("L") { return row.projectID }
        let folded = row.projectName.lowercased()
        return (0..<6).first { "project \($0)" == folded }.map { ProjectID(rawValue: "L\($0)") }
    }

    private func hostLabel(_ host: String) -> String { "label-\(host)" }

    // MARK: The oracle — the algorithm the index replaced

    private func oraclePool(
        _ project: ProjectSummary, _ f: Fixture
    ) -> (active: [SessionSummary], archived: [SessionSummary]) {
        let pool: [SessionSummary]
        if let hostID = project.hostID {
            pool = f.rows.filter { $0.hostID == hostID && $0.projectID == project.id }
                .map { SessionSummary(row: $0, localHostID: local) }
        } else {
            var folded: [SessionID: SessionSummary] = [:]
            for cached in f.cloud { folded[cached.id] = cached }
            for row in f.rows where row.hostID != local {
                guard localProject(row) == project.id else { continue }
                var summary = SessionSummary(row: row, localHostID: local)
                summary.foldedHostLabel = hostLabel(row.hostID)
                folded[summary.id] = summary
            }
            let own = f.rows.filter { $0.hostID == local && $0.projectID == project.id }
                .map { SessionSummary(row: $0, localHostID: local) }
            pool = own + Array(folded.values)
        }
        let active = pool.filter { !$0.archived && !$0.isWorker }.sorted {
            let lhs = ($0.favorite ? 0 : 1, $0.lastUserMessageAt ?? $0.createdAt)
            let rhs = ($1.favorite ? 0 : 1, $1.lastUserMessageAt ?? $1.createdAt)
            if lhs.0 != rhs.0 { return lhs.0 < rhs.0 }
            return lhs.1 > rhs.1
        }
        let archived = pool.filter { $0.archived && !$0.isWorker }
            .sorted { $0.updatedAt > $1.updatedAt }
        return (active, archived)
    }

    private func makeIndex(_ f: Fixture) -> SidebarPoolIndex {
        SidebarPoolIndex(
            rows: f.rows, localHostID: local, localProject: { localProject($0) },
            hostLabel: { hostLabel($0) })
    }

    @Test("every project's pool equals the old algorithm's, order included, on a 1,000-row store")
    func poolsEqualTheOldAlgorithm() {
        let f = fixture()
        #expect(f.rows.count > 1_000)
        let index = makeIndex(f)
        var totalActive = 0, totalArchived = 0
        for project in f.projects {
            let expected = oraclePool(project, f)
            let pool = index.pool(for: project, cloud: f.cloud, wantsArchivedRows: true)
            #expect(pool.active == expected.active, "\(project.name): active pool")
            let archived = SidebarPoolIndex.archivedSummaries(
                from: pool.candidates, localHostID: local)
            #expect(archived == expected.archived, "\(project.name): archived pool")
            #expect(pool.archivedCount == expected.archived.count)
            #expect(index.archivedCandidates(for: project) == pool.candidates)
            totalActive += expected.active.count
            totalArchived += expected.archived.count
        }
        // The fixture exercises what it claims to: plenty of both, favorites ahead of the rest,
        // and the cloud rows (one displaced by the peer chat sharing its id).
        #expect(totalActive > 200 && totalArchived > 500)
        let zero = index.pool(for: f.projects[0], cloud: f.cloud, wantsArchivedRows: false)
        #expect(zero.active.contains { $0.id.rawValue == "cloud0" })
        let one = index.pool(for: f.projects[1], cloud: f.cloud, wantsArchivedRows: false)
        let displaced = one.active.filter { $0.id.rawValue == "s7" }
        #expect(displaced.count == 1 && displaced[0].foldedHostLabel == "label-peer-1")
    }

    @Test("archived rows are only gathered when asked for; the count is always there")
    func archivedRowsOnlyOnDemand() {
        let f = fixture()
        let index = makeIndex(f)
        for project in f.projects {
            let counted = index.pool(for: project, cloud: f.cloud, wantsArchivedRows: false)
            let wanted = index.pool(for: project, cloud: f.cloud, wantsArchivedRows: true)
            #expect(counted.candidates.isEmpty)
            #expect(counted.archivedCount == wanted.candidates.count)
            #expect(counted.active == wanted.active)
        }
    }

    @Test("a snapshot over on-demand pools matches the full one except for the collapsed archived rows")
    func snapshotDiffersOnlyByCollapsedArchivedRows() {
        let f = fixture()
        let index = makeIndex(f)
        let projection = NucleicProjection(
            revision: 1, localHostID: local, hosts: [], projects: [], sessionRows: f.rows,
            workerTrees: [:], supervisorRollups: [:], presentedApprovalsBySession: [:],
            openSessions: [:], updateRequiredEntries: [], diagnostics: [])
        func snapshot(expanded: Set<ProjectID>) -> SidebarPresentationSnapshot {
            let demand = SidebarArchiveDemand(expanded: expanded)
            return SidebarPresentationSnapshot(
                projects: f.projects,
                projectPools: { project in
                    let wants = demand.wants(project)
                    let pool = index.pool(for: project, cloud: f.cloud, wantsArchivedRows: wants)
                    return SidebarProjectPool(
                        active: pool.active, archivedCount: pool.archivedCount,
                        archived: wants
                            ? SidebarPoolIndex.archivedSummaries(
                                from: pool.candidates, localHostID: local)
                            : [])
                },
                recents: [], recentCount: 0, projection: projection, localHostID: local,
                resolveProject: { id in f.projects.first { $0.id == id } },
                arrivedByResuscitation: { _ in false })
        }
        let collapsed = snapshot(expanded: [])
        let all = snapshot(expanded: Set(f.projects.map(\.id)))
        for (c, a) in zip(collapsed.sections, all.sections) {
            #expect(c.archived.isEmpty && c.archivedCount == a.archivedCount)
            #expect(a.archived.count == a.archivedCount, "an expanded group carries every row")
            #expect(c.active == a.active)
        }
        // The expensive part is gone: no presentation row exists for the ~70% of chats archived.
        let built = collapsed.sections.reduce(0) { $0 + $1.active.count + $1.archived.count }
        let builtAll = all.sections.reduce(0) { $0 + $1.active.count + $1.archived.count }
        #expect(built < builtAll / 2)
    }

    @Test("the derivation of 1,000 chats stays inside a generous budget")
    func derivationBudget() {
        let f = fixture()
        let clock = ContinuousClock()
        var pools = 0
        let elapsed = clock.measure {
            let index = makeIndex(f)
            for project in f.projects {
                pools += index.pool(for: project, cloud: f.cloud, wantsArchivedRows: false).active.count
            }
        }
        #expect(pools > 0)
        #expect(elapsed < .milliseconds(200), "pools for ~1,000 chats took \(elapsed)")
    }
}

/// The store-level half: archived rows follow the view's expansion and search, the fold telemetry
/// carries the derive time, and the archived memo survives folds that leave the archive alone.
@MainActor
@Suite("Sidebar archived rows on demand", .serialized, .isolatedContainerSettings)
struct SidebarArchiveDemandTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeStore() -> AppStore {
        let store = AppStore(
            database: try! GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) }),
            transcriptsDir: FileManager.default.temporaryDirectory
                .appendingPathComponent("sidebar-demand-\(UUID().uuidString)", isDirectory: true),
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { _ in
            ScriptedBackend { e, _ in e.emit(.runFinished(RunFinished(outcome: .completed))) }
        }
        store.projectionLocalReady = true
        return store
    }

    /// A peer chat on `project`; it folds under this Mac's section of that project.
    private func chat(
        _ id: String, project: ProjectID, title: String = "chat", index: Int = 0,
        archived: Bool = false, lastSeq: UInt64 = 1
    ) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: SessionID(rawValue: id), projectID: project.rawValue, projectName: "demo",
            backend: .claudeCode, status: .running, title: title, branch: "nucleic/x",
            lastSeq: lastSeq, diffStat: nil, archived: archived,
            updatedAt: t0.addingTimeInterval(Double(index)),
            lastUserMessageAt: t0.addingTimeInterval(Double(index)), createdAt: t0)
    }

    private func connect(_ store: AppStore, _ sessions: [WireSessionSummary]) async
        -> HydrangeaProjectionConnectionID
    {
        let connection = await store.projectionStore.connect(
            hostID: "peer-a", hostLabel: "Mac peer-a",
            capabilities: WireCapabilities(
                canModifyToolInput: false, allowAlwaysScopes: [],
                canServeTreeApprovals: true, canServeUnifiedProjection: true),
            connectivity: .connected(transport: .lan))
        await store.projectionStore.setPeerFacets(
            NucleicFacetCodec.setting(
                NucleicPeerFacet(), namespace: NucleicFacetNamespace.projection),
            for: "peer-a", connection: connection)
        await store.projectionStore.replaceSessions(sessions, for: "peer-a", connection: connection)
        return connection
    }

    private func sectionFor(_ store: AppStore, _ project: ProjectSummary) throws -> SidebarProjectSection {
        try #require(store.sidebarPresentation.sections.first { $0.project.id == project.id })
    }

    /// A local project with 30 active and `archived` archived peer chats folded under it.
    private func populated(archived: Int = 120) async throws
        -> (store: AppStore, project: ProjectSummary, connection: HydrangeaProjectionConnectionID,
            repo: GitTestRepo)
    {
        let repo = try await GitTestRepo()
        let store = makeStore()
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let summary = ProjectSummary(project)
        let sessions = (0..<30).map { chat("act-\($0)", project: project.id, index: 1_000 + $0) }
            + (0..<archived).map {
                chat("arc-\($0)", project: project.id, title: "old \($0)", index: $0, archived: true)
            }
        let connection = await connect(store, sessions)
        await store.projectionPublish()
        return (store, summary, connection, repo)
    }

    @Test("a collapsed project carries its archived count and no archived rows")
    func collapsedProjectHoldsOnlyTheCount() async throws {
        let (store, project, _, repo) = try await populated()
        defer { repo.cleanup() }
        let section = try sectionFor(store, project)
        #expect(section.active.count == 30)
        #expect(section.archivedCount == 120)
        #expect(section.archived.isEmpty, "nothing draws them, so nothing builds them")
    }

    @Test("expanding the group builds its rows at once, newest activity first; collapsing drops them")
    func expandingBuildsRows() async throws {
        let (store, project, _, repo) = try await populated()
        defer { repo.cleanup() }
        let other = store.sidebarPresentationAssignments

        store.setSidebarArchiveExpanded(true, for: project.id)
        #expect(store.sidebarPresentationAssignments == other + 1, "re-derived synchronously")
        var section = try sectionFor(store, project)
        #expect(section.archived.count == 120 && section.archivedCount == 120)
        #expect(section.archived.map(\.title).first == "old 119", "newest activity first")
        #expect(section.archived.allSatisfy { $0.archived })

        store.setSidebarArchiveExpanded(true, for: project.id)
        #expect(store.sidebarPresentationAssignments == other + 1, "an unchanged demand derives nothing")

        store.setSidebarArchiveExpanded(false, for: project.id)
        section = try sectionFor(store, project)
        #expect(section.archived.isEmpty && section.archivedCount == 120)
    }

    @Test("a live search builds archived rows for every project, and ends with them")
    func searchBuildsRows() async throws {
        let (store, project, _, repo) = try await populated()
        defer { repo.cleanup() }
        store.setSidebarSearchLive(true)
        #expect(try sectionFor(store, project).archived.count == 120)
        store.setSidebarSearchLive(false)
        #expect(try sectionFor(store, project).archived.isEmpty)
    }

    @Test("a change to a collapsed archived chat leaves the snapshot alone; the count moving does not")
    func collapsedArchiveChangesAreInvisible() async throws {
        let (store, project, connection, repo) = try await populated()
        defer { repo.cleanup() }
        let assignments = store.sidebarPresentationAssignments

        await store.projectionStore.upsertSession(
            chat("arc-5", project: project.id, title: "renamed while archived", index: 5, archived: true),
            for: "peer-a", connection: connection)
        await store.projectionPublish()
        #expect(store.sidebarPresentationAssignments == assignments)

        await store.projectionStore.upsertSession(
            chat("arc-5", project: project.id, index: 5, archived: false),
            for: "peer-a", connection: connection)
        await store.projectionPublish()
        #expect(store.sidebarPresentationAssignments == assignments + 1)
        let section = try sectionFor(store, project)
        #expect(section.archivedCount == 119 && section.active.count == 31)
    }

    @Test("the archived memo serves folds that leave the archive alone, and misses when it changes")
    func archivedMemoSurvivesFolds() async throws {
        let (store, project, connection, repo) = try await populated()
        defer { repo.cleanup() }
        store.setSidebarArchiveExpanded(true, for: project.id)
        let misses = store.archivedSummariesCacheMisses
        let hits = store.archivedSummariesCacheHits
        let folds = store.projectionFoldCount

        // Folds that move only an active chat: the archive's candidate rows are all equal.
        for round in 1...4 {
            await store.projectionStore.upsertSession(
                chat("act-3", project: project.id, index: 1_003, lastSeq: UInt64(1 + round)),
                for: "peer-a", connection: connection)
            await store.projectionPublish()
        }
        #expect(store.projectionFoldCount >= folds + 4)
        #expect(store.archivedSummariesCacheMisses == misses, "the old epoch missed on every fold")
        #expect(store.archivedSummariesCacheHits >= hits + 4, "one hit per fold's derive")

        // An archived chat changing is a different answer.
        await store.projectionStore.upsertSession(
            chat("arc-7", project: project.id, title: "renamed", index: 7, archived: true),
            for: "peer-a", connection: connection)
        await store.projectionPublish()
        #expect(store.archivedSummariesCacheMisses == misses + 1)
        #expect(try sectionFor(store, project).archived.first { $0.sessionID.rawValue == "arc-7" }?.title
            == "renamed")
        // ...and the next fold hits again.
        await store.projectionStore.upsertSession(
            chat("act-3", project: project.id, index: 1_003, lastSeq: 9),
            for: "peer-a", connection: connection)
        await store.projectionPublish()
        #expect(store.archivedSummariesCacheMisses == misses + 1)
    }

    @Test("the standalone read shares the memo with the derive")
    func standaloneReadSharesTheMemo() async throws {
        let (store, project, _, repo) = try await populated()
        defer { repo.cleanup() }
        store.setSidebarArchiveExpanded(true, for: project.id)
        let hits = store.archivedSummariesCacheHits
        let standalone = store.archivedSummaries(for: project)
        #expect(store.archivedSummariesCacheHits == hits + 1)
        #expect(standalone.map(\.id) == (try sectionFor(store, project)).archived.map(\.sessionID))
    }

    @Test("a published fold reports the time its sidebar refresh took")
    func publicationReportsDeriveTime() async throws {
        let (store, project, connection, repo) = try await populated()
        defer { repo.cleanup() }
        await store.projectionStore.upsertSession(
            chat("act-1", project: project.id, title: "moved", index: 1_001),
            for: "peer-a", connection: connection)
        await store.projectionPublish()
        let last = try #require(store.projectionFoldTelemetry.lastPublication)
        if last.disposition == .published {
            let derive = try #require(last.derive, "a published fold derived the sidebar")
            let publish = try #require(last.publish)
            #expect(derive >= .zero && derive <= publish, "the derive is part of the accept")
        } else {
            #expect(last.derive == nil, "a fold that was not published derived nothing")
        }
        store.refreshSidebarPresentation()
        #expect(store.sidebarLastDeriveDuration != nil)
    }

    @Test("a 1,000-chat store derives its sidebar inside a generous budget, building active rows only")
    func derivationOfAThousandChats() async throws {
        let (store, project, _, repo) = try await populated(archived: 900)
        defer { repo.cleanup() }
        let clock = ContinuousClock()
        let elapsed = clock.measure { _ = store.refreshSidebarPresentation() }
        #expect(elapsed < .milliseconds(200), "the derive took \(elapsed)")
        let snapshot = store.sidebarPresentation
        let built = snapshot.sections.reduce(0) { $0 + $1.active.count + $1.archived.count }
        let section = try sectionFor(store, project)
        #expect(section.archivedCount == 900)
        #expect(built <= 30 + 8 && section.archived.isEmpty,
                "rows built: \(built) — the 900 archived chats have none")
    }

    @Test("resetting the demand drops every expansion and the search flag, and the next derive carries no archived rows")
    func resetClearsTheDemand() async throws {
        let (store, project, _, repo) = try await populated()
        defer { repo.cleanup() }
        store.setSidebarArchiveExpanded(true, for: project.id)
        store.setSidebarSearchLive(true)
        #expect(try sectionFor(store, project).archived.count == 120)

        let assignments = store.sidebarPresentationAssignments
        store.resetSidebarArchiveDemand()
        #expect(store.sidebarArchiveDemand == SidebarArchiveDemand())
        #expect(store.sidebarPresentationAssignments == assignments + 1, "re-derived once")
        var section = try sectionFor(store, project)
        #expect(section.archived.isEmpty && section.archivedCount == 120)

        // A later fold derives under the cleared demand too.
        store.refreshSidebarPresentation()
        section = try sectionFor(store, project)
        #expect(section.archived.isEmpty)

        // Nothing set, nothing to do.
        let settled = store.sidebarPresentationAssignments
        store.resetSidebarArchiveDemand()
        #expect(store.sidebarPresentationAssignments == settled)
    }
}
