import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaVaultExecutorConformance
import Testing

@testable import HydrangeaVault

// The fill broker (credential vault plan §6.2.3 table B, §6.2.5 P3): every refusal code from the fake executor, in
// table B's order; the workspace check; the check before sealing; B9's rules; handles; the breaker's three keys; a held
// rotation; the remote fail-closed default; TOTP; the list; the operator handoff; the audit and its rate limit. Every
// test scans what it captured for the sentinels (`BrokerSentinels.leaks`) and names places, never values.

@Suite("Vault fill broker")
struct VaultBrokerTests {
    typealias F = VaultArrivalFixture
    typealias B = BrokerFixture

    static let evilPage = VaultConformancePage.otherOrigin(
        top: "https://evil.example.net", frame: "https://evil.example.net")

    // MARK: Helpers

    /// A harness with the fixture entry (after `edit`) established and a fake executor registered.
    static func prepared(
        page: VaultConformancePage = .secureLogin, faults: Set<VaultFakeExecutor.Fault> = [],
        allowsFake: Bool = true, approvalPort: Bool = true,
        _ edit: (inout VaultEntry) -> Void = { _ in }
    ) async throws -> (h: BrokerHarness, handle: String, executorID: String, fake: VaultFakeExecutor) {
        let h = BrokerHarness(allowsFake: allowsFake, approvalPort: approvalPort)
        try await h.establish(try B.entry(edit))
        let fake = try await h.registerFake(page: page, faults: faults)
        let executorID = await fake.record.executorID
        let handle = try #require(await h.handle())
        return (h, handle, executorID, fake)
    }

    /// The outcome's code, and the last `fillRefused` draft: that code, the entry, this device, the session, the
    /// executor when one was chosen, no site, a seq, and `stage:released` exactly when the secret was sent (F1).
    static func expectRefusal(
        _ outcome: VaultFillOutcome, _ code: VaultFillRefusal, in h: BrokerHarness, executorID: String? = nil,
        entryID: UUID? = VaultArrivalFixture.entryID, sessionID: String = "session-alpha-0001", released: Bool = false,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(outcome.refusal == code, "outcome", sourceLocation: sourceLocation)
        if case .refused(_, let seq) = outcome { #expect(seq != nil, "audit seq", sourceLocation: sourceLocation) }
        let draft = h.drafts(.fillRefused).last
        #expect(draft?.reason == code.rawValue, "audit reason", sourceLocation: sourceLocation)
        #expect(draft?.entryID == entryID, "audit entry", sourceLocation: sourceLocation)
        #expect(draft?.sessionID == sessionID, "audit session", sourceLocation: sourceLocation)
        #expect(draft?.requesterDeviceID == B.brokerDevice.deviceID, "audit requester", sourceLocation: sourceLocation)
        let parsed = VaultFillAuditFields.parse(draft?.fields)
        #expect(parsed.executorID == executorID, "audit executor", sourceLocation: sourceLocation)
        #expect(parsed.siteDigest == nil, "audit site", sourceLocation: sourceLocation)
        #expect(
            (draft?.fields ?? []).contains(VaultBroker.releasedStageField) == released, "audit stage",
            sourceLocation: sourceLocation)
        #expect(BrokerSentinels.leaks(h, values: [outcome]).isEmpty, "a sentinel leaked", sourceLocation: sourceLocation)
    }

    static func perUse(_ entry: inout VaultEntry) { entry.grant.mode = .perUse }

    // MARK: The whole path

    @Test("A standing fill reaches the fake executor and comes back through a verified receipt")
    func standingFill() async throws {
        let (h, handle, executorID, fake) = try await Self.prepared()
        let outcome = await h.fill(handle)
        #expect(outcome.filledFields == [.password])
        if case .filled(_, let seq) = outcome { #expect(seq != nil) }
        #expect(await fake.holds(B.password, in: .password), "the executor does not hold the entry's password")
        #expect(h.transport.callLog == ["hostFor", "executors", "attest", "fill"])
        let seen = try #require(h.transport.fillRequests.first)
        #expect(seen.entryVersion == 1)
        #expect(seen.fields == [.password])
        #expect(seen.submit, "a password fill submits by default")

        let requested = try #require(h.drafts(.fillRequested).first)
        #expect(VaultFillAuditFields.parse(requested.fields).executorID == executorID)
        let filled = try #require(h.drafts(.filled).first)
        #expect(filled.entryID == F.entryID)
        #expect(filled.entryVersion == 1)
        #expect(filled.requesterDeviceID == B.brokerDevice.deviceID)
        #expect(filled.executorHostDeviceID == B.brokerDevice.deviceID)
        #expect(filled.sessionID == "session-alpha-0001")
        let parsed = VaultFillAuditFields.parse(filled.fields)
        #expect(parsed.executorID == executorID)
        #expect(
            parsed.siteDigest.map { VaultFillAuditFields.sitePrefix + $0 }
                == VaultFillAuditFields.site(origin: "https://login.example.com", entryID: F.entryID))
        #expect(parsed.filled == [.password])

        let exec8 = String(executorID.prefix(8))
        #expect(h.logs.values.contains(
            "vault: fill requested entry \(h.vault.id8) session session- executor \(exec8) on receiver"))
        #expect(h.logs.values.contains(
            "vault: filled entry \(h.vault.id8) session session- executor \(exec8) fields password mode axSet"))
        let listed = await h.broker.list(origin: nil, in: B.session())
        #expect(BrokerSentinels.leaks(h, values: [outcome, listed]).isEmpty, "a sentinel leaked")
    }

    // MARK: Table B, row by row

    @Test("B1: a guessed or malformed handle is entryUnavailable; a field the entry lacks is entryUnavailable at B7")
    func entryUnavailable() async throws {
        let (h, handle, executorID, fake) = try await Self.prepared { $0.username = nil }
        for guess in ["vh1_" + String(repeating: "a", count: 26), "vh1_short", "", handle + "x", F.entryID.uuidString] {
            Self.expectRefusal(await h.fill(guess), .entryUnavailable, in: h, entryID: nil)
        }
        #expect(h.transport.callLog.isEmpty, "a refusal before B4 contacted the executor side")
        // F9: the named fields are B7's question, after the grant and the page.
        for fields in [[VaultFillField.username], [VaultFillField(rawValue: "creditCard")], []] {
            Self.expectRefusal(await h.fill(handle, fields: fields), .entryUnavailable, in: h, executorID: executorID)
        }
        #expect(!h.transport.callLog.contains("fill"), "a field the entry lacks released a secret")
        #expect(await fake.fieldsSetCount() == 0)
        #expect(!(await h.broker.isSuspended("session-alpha-0001")), "a field the entry lacks counted as a misfill")
    }

    @Test("B2 and B3: disabled, hard-expired, lease-expired and another product refuse before any executor")
    func grantAndProduct() async throws {
        let cases: [(VaultFillRefusal, @Sendable (inout VaultEntry) -> Void)] = [
            (.grantDisabled, { $0.grant.mode = .disabled }),
            (.grantHardExpired, { $0.limits.notAfter = VaultTestData.date(700_000_000) }),
            (.grantLeaseExpired, {
                $0.grantLease = VaultGrantLease(expiresAt: VaultTestData.date(700_000_000), renewedBy: "relay-mac")
            }),
            (.productNotAllowed, { $0.grant.products = ["another-product"] }),
        ]
        for (code, edit) in cases {
            let h = BrokerHarness()
            try await h.establish(try B.entry(edit))
            try await h.registerFake()
            // The list never offers an entry to a product its grant does not name (D2), so the handle comes from a
            // session of that product under the same lease token (a handle depends on the lease token only).
            let lister = code == .productNotAllowed ? B.session(product: "another-product") : B.session()
            let handle = try #require(await h.handle(in: lister))
            Self.expectRefusal(await h.fill(handle), code, in: h)
            #expect(h.transport.callLog.isEmpty, "\(code.rawValue) contacted the executor side")
        }
    }

    @Test("B5: a wrong nonce, a bad signature and a replayed attestation are attestationInvalid")
    func attestationInvalid() async throws {
        for fault in [VaultFakeExecutor.Fault.attestWrongNonce, .attestBadSignature] {
            let (h, handle, executorID, fake) = try await Self.prepared(faults: [fault])
            Self.expectRefusal(await h.fill(handle), .attestationInvalid, in: h, executorID: executorID)
            #expect(!h.transport.callLog.contains("fill"), "\(fault.rawValue) released a secret")
            #expect(h.transport.callLog.last == "cancel")
            #expect(await fake.fieldsSetCount() == 0)
        }
        // The replay: the second fill gets the first fill's attestation, whose nonce was used.
        let (h, handle, executorID, _) = try await Self.prepared(faults: [.attestReplay])
        #expect(await h.fill(handle).filledFields == [.password])
        Self.expectRefusal(await h.fill(handle), .attestationInvalid, in: h, executorID: executorID)
        #expect(h.transport.fillRequests.count == 1, "the replayed attestation released a secret")
    }

    @Test("B9: denied, cancelled, timed out and no port refuse approvalDenied; granted fills")
    func approvals() async throws {
        let (h, handle, executorID, _) = try await Self.prepared(Self.perUse)
        h.approvals.answer(.deny(reason: "no"), .cancelRun)
        Self.expectRefusal(await h.fill(handle), .approvalDenied, in: h, executorID: executorID)
        Self.expectRefusal(await h.fill(handle), .approvalDenied, in: h, executorID: executorID)
        #expect(h.drafts(.fillDenied).count == 2)
        #expect(h.logs.values.contains("vault: approval denied entry \(h.vault.id8) session session-"))

        let request = try #require(h.approvals.requests.first)
        #expect(request.toolName == "credentials_fill")
        #expect(request.risk == .network)
        // F12: the attested origin and app lead; the author's label follows, in quotes.
        #expect(request.title == "https://login.example.com in com.example.fakebrowser: fill \"Sentinel login\" in workspace-fake")
        #expect(request.sessionID.rawValue == "session-alpha-0001")

        // Two denials stop the cards for the breaker window (F5); after it, the person is asked again.
        h.vault.clock.advance(VaultBreaker.windowMilliseconds)
        #expect(await h.fill(handle).filledFields == [.password])
        #expect(h.drafts(.fillApprovalRequested).count == 3)
        #expect(h.drafts(.fillApproved).count == 1)
        #expect(h.logs.values.contains("vault: approval requested entry \(h.vault.id8) session session-"))
        #expect(h.logs.values.contains("vault: approval granted entry \(h.vault.id8) session session-"))

        // The timeout passes when the test fires the broker's timer: no wait on the system clock.
        h.approvals.neverAnswer()
        let timingOut = Task { await h.fill(handle) }
        #expect(await h.eventually { h.approvals.requests.count == 4 }, "the fourth fill never asked")
        #expect(await h.eventually { h.approvalTimer.waiting == 1 }, "the timeout never started")
        h.approvalTimer.fire()
        Self.expectRefusal(await timingOut.value, .approvalDenied, in: h, executorID: executorID)
        #expect(h.drafts(.fillDenied).last?.reason == "timedOut")
        #expect(h.logs.values.contains("vault: approval timedOut entry \(h.vault.id8) session session-"))
        #expect(h.transport.fillRequests.count == 1)

        let (n, nHandle, nExecutorID, _) = try await Self.prepared(approvalPort: false, Self.perUse)
        Self.expectRefusal(await n.fill(nHandle), .approvalDenied, in: n, executorID: nExecutorID)
        #expect(n.drafts(.fillApprovalRequested).isEmpty)
    }

    // MARK: Rule E

    @Test("A held rotation is never filled: the active record's secret and version are")
    func heldRotationNotFilled() async throws {
        let h = BrokerHarness()
        try await h.establish(try B.entry())
        let rotation = try B.entry(version: 2, msOffset: 2_000, by: F.daemonAuthor) {
            $0.secret = .password(B.rotatedPassword)
            $0.username = B.rotatedUsername
        }
        try await h.vault.deliver(rotation, from: F.daemonAuthor)
        #expect(await h.vault.replicator.localView(F.entryID)?.held?.entry.version == 2)
        let fake = try await h.registerFake()
        let handle = try #require(await h.handle())

        #expect(await h.fill(handle, fields: [.username, .password]).filledFields == [.username, .password])
        #expect(h.transport.fillRequests.last?.entryVersion == 1, "the sealed version is not the active record's")
        #expect(h.drafts(.filled).last?.entryVersion == 1)
        #expect(await fake.holds(B.password, in: .password), "the active password was not filled")
        #expect(!(await fake.holds(B.rotatedPassword, in: .password)), "the held rotation's password was filled")
        #expect(await fake.holds(B.username, in: .username), "the active username was not filled")
        #expect(!(await fake.holds(B.rotatedUsername, in: .username)), "the held rotation's username was filled")
        #expect(BrokerSentinels.leaks(h).isEmpty, "a sentinel leaked")
    }

    // MARK: Handles

    // MARK: Breaker

    @Test("Breaker: three misfills in a session suspend it and the entry; a new session stays suspended by the entry")
    func breakerSessionAndEntry() async throws {
        let (h, handle, executorID, _) = try await Self.prepared(page: Self.evilPage)
        for _ in 0..<3 { Self.expectRefusal(await h.fill(handle), .originMismatch, in: h, executorID: executorID) }
        #expect(await h.broker.isSuspended("session-alpha-0001"))
        let trips = h.drafts(.breakerTripped)
        #expect(trips.map { VaultFillAuditFields.breakerKeyValue($0.fields) } == ["session", "entry"])
        #expect(trips.allSatisfy { $0.reason == "3" })
        #expect(h.logs.values.contains("vault: breaker tripped session session- after 3 misfills"))
        #expect(h.logs.values.contains("vault: breaker tripped entry \(h.vault.id8) after 3 misfills"))

        let calls = h.transport.callLog.count
        Self.expectRefusal(await h.fill(handle), .vaultSuspended, in: h, entryID: nil)
        #expect(h.transport.callLog.count == calls, "a suspended session contacted the executor side")

        // A new session for the same entry: still suspended (the entry key), though its own session key is clean.
        let next = B.session("session-gamma-0003", token: "lease-token-gamma")
        let nextHandle = try #require(await h.handle(in: next))
        Self.expectRefusal(await h.fill(nextHandle, in: next), .vaultSuspended, in: h, sessionID: "session-gamma-0003")
        #expect(!(await h.broker.isSuspended("session-gamma-0003")))
        #expect(await h.broker.list(origin: nil, in: next).first?.notFillableReason == "vaultSuspended")

        // Resumes are the host's: the entry, then the session.
        await h.broker.resumeEntry(F.entryID)
        Self.expectRefusal(
            await h.fill(nextHandle, in: next), .originMismatch, in: h, executorID: executorID,
            sessionID: "session-gamma-0003")
        Self.expectRefusal(await h.fill(handle), .vaultSuspended, in: h, entryID: nil)
        await h.broker.resumeSession("session-alpha-0001")
        #expect(!(await h.broker.isSuspended("session-alpha-0001")))
        Self.expectRefusal(await h.fill(handle), .originMismatch, in: h, executorID: executorID)
        #expect(h.drafts(.breakerResumed).map { VaultFillAuditFields.breakerKeyValue($0.fields) } == ["entry", "session"])
        #expect(h.logs.values.contains("vault: breaker resumed session session-"))
    }

    // MARK: Remote hosts

    // MARK: TOTP

    // MARK: List

    // MARK: Operator handoff

    // MARK: Audit

    @Test("The broker's description and dump carry nothing")
    func brokerRedacted() async throws {
        let (h, handle, _, _) = try await Self.prepared()
        _ = await h.fill(handle)
        #expect(String(describing: h.broker) == "VaultBroker(redacted)")
        var dumped = ""
        dump(h.broker, to: &dumped)
        #expect(!dumped.contains(handle), "the dump holds a handle")
        let session = B.session()
        #expect(!String(describing: session).contains("lease-token-alpha"), "the lease token is printed")
        var dumpedSession = ""
        dump(session, to: &dumpedSession)
        #expect(!dumpedSession.contains("lease-token-alpha"), "the lease token is dumped")
    }

    // MARK: Review findings and owner decisions of 2026-11-14

    @Test("F1: made-up handles and full refusal windows never cost a sent secret its own released event")
    func releasedAlwaysAudited() async throws {
        let (h, handle, executorID, fake) = try await Self.prepared()
        let junk = "vh1_" + String(repeating: "e", count: 26)
        for _ in 0..<12 { _ = await h.fill(junk) }
        #expect(h.drafts(.fillRefused).count == 10)
        // Refusals after the entry is known have their own allowance: made-up handles did not use it.
        h.transport.route(B.workspace, to: nil)
        for _ in 0..<10 { Self.expectRefusal(await h.fill(handle), .executorUnreachable, in: h) }
        #expect(h.drafts(.fillRefused).count == 20)
        // Both windows are now full. The fill is sent and its receipt is lost.
        h.transport.route(B.workspace, to: B.brokerDevice.deviceID)
        h.transport.losesReceipts(true)
        let outcome = await h.fill(handle)
        Self.expectRefusal(outcome, .executorFailed, in: h, executorID: executorID, released: true)
        #expect(h.drafts(.fillRefused).count == 21, "the released refusal was suppressed")
        #expect(await fake.holds(B.password, in: .password), "the fill did not reach the executor")
        // A send that returned nothing may or may not have reached the executor: the log says "possibly released".
        #expect(h.logs.values.contains {
            $0.hasSuffix("reason executorFailed executor \(executorID.prefix(8)) possibly released")
        })
    }

    @Test("F12: a hostile label cannot pass for the site on the approval card")
    func hostileLabelOnCard() async throws {
        let hostile = "<b>Bank</b> on https://bank.example.com \"x\" \u{201C}y\u{201D} \u{202E}moc.live\u{2066}"
            + String(repeating: "z", count: 40)
        let h = BrokerHarness()
        try await h.establish(try B.entry {
            $0.grant.mode = .perUse
            $0.label = hostile
        })
        try await h.registerFake()
        let listed = try #require(VaultFillChecks.cleanedForAgent(hostile))
        let handle = try #require(await h.handle(listed))
        #expect(await h.fill(handle).filledFields == [.password])
        let title = try #require(h.approvals.requests.first?.title)
        let prefix = "https://login.example.com in com.example.fakebrowser: fill \""
        let suffix = "\" in workspace-fake"
        #expect(title.hasPrefix(prefix), "the card does not lead with the attested origin and app")
        #expect(title.hasSuffix(suffix))
        let shown = title.dropFirst(prefix.count).dropLast(suffix.count)
        #expect(shown.hasPrefix("bBank/b on https://bank.example.com x y moc.live"))
        #expect(shown.count == 64)
        #expect(!shown.contains("\""), "the label closed its own quotes")
        #expect(!title.contains("<") && !title.contains(">"))
        #expect(title.unicodeScalars.allSatisfy {
            $0.properties.generalCategory != .format && $0.properties.generalCategory != .control
        }, "a bidirectional or control character reached the card")
        #expect(BrokerSentinels.leaks(h).isEmpty, "a sentinel leaked")
    }

    // MARK: The second look is checked as it stands

    /// A per-use entry whose approval takes 11 s (so the second look happens) and whose first attestation passed.
    static func slowApproval(
        _ h: BrokerHarness
    ) {
        let clock = h.monotonic
        h.approvals.whileWaiting { clock.advance(11_000_000_000) }
    }

    // MARK: The entry is the last thing read before sealing

    /// How a fill reaches the check before sealing: a standing grant (no approval), a per-use grant answered at once,
    /// and a per-use grant answered after 11 s, which takes a second attestation first.
    private enum SealPath: CaseIterable {
        case standing, perUse, afterSecondAttestation

        func edit(_ entry: inout VaultEntry) {
            if self != .standing { entry.grant.mode = .perUse }
        }
    }

    private enum LastCheckChange: CaseIterable {
        case disabled, grantNarrowed, rotated

        func edit(_ entry: inout VaultEntry) {
            switch self {
            case .disabled: entry.grant.mode = .disabled
            case .grantNarrowed: entry.grant.devices = [F.relay.deviceID]
            case .rotated:
                entry.secret = .password(B.rotatedPassword)
                entry.username = B.rotatedUsername
            }
        }
    }

    private static let lastCheckSeams: [(BrokerWaitHooks.Seam, Int)] = [
        (.leaseRenewal, BrokerWaitHooks.leaseRenewalOfTheLastCheck),
        (.hostFacts, BrokerWaitHooks.hostFactsOfTheLastCheck),
    ]

    @Test("Before sealing: a disable, a narrowed grant or a rotation landing during the last check's waits stops the fill")
    func changesDuringTheLastCheck() async throws {
        for path in SealPath.allCases {
            for (seam, call) in Self.lastCheckSeams {
                for change in LastCheckChange.allCases {
                    let place = "\(path) \(seam) \(change)"
                    let (h, handle, executorID, fake) = try await Self.prepared { path.edit(&$0) }
                    let changed = try B.entry(version: 2, msOffset: 2_000) {
                        path.edit(&$0)
                        change.edit(&$0)
                    }
                    let vault = h.vault
                    if path == .afterSecondAttestation { Self.slowApproval(h) }
                    h.waits.during(seam, call: call) { try? await vault.deliver(changed, from: F.macAuthor) }

                    // The rows ran on the entry read first; only the entry read after the last wait sees the change, and
                    // refuses with the same code for each of them: the agent learns nothing of what changed.
                    Self.expectRefusal(await h.fill(handle), .entryUnavailable, in: h, executorID: executorID)
                    #expect(h.waits.fired(seam), "the change did not land in the wait (\(place))")
                    #expect(await h.vault.effective()?.version == 2, "the change did not apply (\(place))")
                    #expect(
                        h.transport.attestRequests.count == (path == .afterSecondAttestation ? 2 : 1),
                        "the second look did or did not happen as the path says (\(place))")
                    #expect(h.transport.fillRequests.isEmpty, "a fill was sent (\(place))")
                    #expect(!h.transport.callLog.contains("fill"), "a fill was sent (\(place))")
                    #expect(h.transport.callLog.last == "cancel", "the nonce was not cancelled (\(place))")
                    #expect(
                        h.transport.callLog.filter { $0 == "cancel" }.count == (path == .afterSecondAttestation ? 2 : 1),
                        "the current nonce was not the one cancelled (\(place))")
                    #expect(await fake.fieldsSetCount() == 0, "a field was set (\(place))")
                    #expect(h.drafts(.filled).isEmpty)
                    #expect(!(await h.broker.isSuspended("session-alpha-0001")), "the change counted as a misfill (\(place))")
                    #expect(h.drafts(.breakerTripped).isEmpty)
                    #expect(BrokerSentinels.leaks(h).isEmpty, "a sentinel leaked (\(place))")
                }
            }
        }
    }

    // MARK: The audit after the send, the approval event, the tables, the clocks

}

extension VaultFillAuditFields {
    /// The breaker key a breaker event's `fields` carry (`key:<name>`), for the tests.
    static func breakerKeyValue(_ fields: [String]?) -> String? {
        fields?.first { $0.hasPrefix(keyPrefix) }.map { String($0.dropFirst(keyPrefix.count)) }
    }
}
