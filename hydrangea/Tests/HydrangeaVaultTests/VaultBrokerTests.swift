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

    @Test("B0: a vault turned off refuses vaultDisabled and contacts nothing")
    func vaultDisabled() async throws {
        let (h, handle, _, _) = try await Self.prepared()
        await h.broker.setEnabled(false)
        let outcome = await h.fill(handle)
        Self.expectRefusal(outcome, .vaultDisabled, in: h, entryID: nil)
        #expect(h.transport.callLog.isEmpty)
        #expect(await h.broker.list(origin: nil, in: B.session()).isEmpty)
    }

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

    @Test("B7, not B1 (F9): an entry the agent may not use says nothing about the fields it has")
    func namedFieldsAfterTheGrant() async throws {
        let (h, handle, _, _) = try await Self.prepared {
            $0.grant.mode = .disabled
            $0.totp = nil
        }
        Self.expectRefusal(await h.fill(handle, fields: [.totp]), .grantDisabled, in: h)
        Self.expectRefusal(await h.fill(handle, fields: [.password]), .grantDisabled, in: h)
        #expect(h.transport.callLog.isEmpty)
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

    @Test("B4: a workspace outside the session is workspaceNotAllowed, a misfill, and no executor is contacted")
    func workspaceOutsideSession() async throws {
        let (h, handle, _, _) = try await Self.prepared()
        for (index, workspace) in [B.otherWorkspace, "a-workspace-the-agent-made-up", B.otherWorkspace].enumerated() {
            let outcome = await h.fill(handle, target: VaultFillTarget(workspaceID: workspace))
            Self.expectRefusal(outcome, .workspaceNotAllowed, in: h)
            #expect(await h.broker.isSuspended("session-alpha-0001") == (index == 2), "misfill \(index)")
        }
        #expect(h.transport.callLog.isEmpty, "the executor side was contacted")

        // A session with no workspaces refuses everything (a fresh broker, so the session key above plays no part).
        let (e, _, _, _) = try await Self.prepared()
        let empty = B.session("session-empty-0002", token: "lease-token-empty", workspaces: [])
        let emptyHandle = try #require(await e.handle(in: empty))
        Self.expectRefusal(
            await e.fill(emptyHandle, in: empty), .workspaceNotAllowed, in: e, sessionID: "session-empty-0002")
        #expect(e.transport.callLog.isEmpty)
    }

    @Test("B4: no host for the workspace, or a host with no executor, is executorUnreachable")
    func executorUnreachable() async throws {
        let (h, handle, _, _) = try await Self.prepared()
        h.transport.route(B.workspace, to: nil)
        Self.expectRefusal(await h.fill(handle), .executorUnreachable, in: h)
        #expect(h.transport.callLog == ["hostFor"])

        let bare = BrokerHarness()
        try await bare.establish(try B.entry())
        let bareHandle = try #require(await bare.handle())
        Self.expectRefusal(await bare.fill(bareHandle), .executorUnreachable, in: bare)
        #expect(bare.transport.callLog == ["hostFor", "executors"])
    }

    @Test("B4: a fake in a production broker, or an executor the grant does not name, is executorNotAllowed")
    func executorNotAllowed() async throws {
        let (h, handle, _, _) = try await Self.prepared(allowsFake: false)
        Self.expectRefusal(await h.fill(handle), .executorNotAllowed, in: h)
        #expect(!h.transport.callLog.contains("attest"))
        #expect(h.logs.values.contains { $0.hasSuffix("refused reason fakeNotAllowed") })

        let (g, gHandle, _, _) = try await Self.prepared { $0.grant.executors = ["nucleic.macos-guest-ax"] }
        Self.expectRefusal(await g.fill(gHandle), .executorNotAllowed, in: g)
        #expect(!g.transport.callLog.contains("attest"))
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

    @Test("B5: age is the broker's monotonic send-to-receipt time; the executor's clock is never compared")
    func attestationAge() async throws {
        // 2.1 s in flight is refused, whatever the attestation's stamp says.
        let (h, handle, executorID, _) = try await Self.prepared()
        h.transport.setAttestDelay(nanoseconds: 2_100_000_000)
        Self.expectRefusal(await h.fill(handle), .attestationInvalid, in: h, executorID: executorID)
        #expect(h.transport.fillRequests.isEmpty)

        // An executor host whose clock is ten minutes ahead, or behind, is accepted when the answer arrives in time.
        for offset in [Int64(600_000), -600_000] {
            let skewed = BrokerHarness()
            try await skewed.establish(try B.entry())
            try await skewed.registerFake(clock: { UInt64(Int64(VaultFakeExecutor.wallClock()) + offset) })
            skewed.transport.setAttestDelay(nanoseconds: 1_900_000_000)
            let skewedHandle = try #require(await skewed.handle())
            #expect(await skewed.fill(skewedHandle).filledFields == [.password], "skew \(offset)")
        }
    }

    @Test("B6 and B7: each page the fake attests refuses with its code, counts as a misfill and releases nothing")
    func pageChecks() async throws {
        let cases: [(VaultConformancePage, VaultFillRefusal, [VaultFillField]?)] = [
            (Self.evilPage, .originMismatch, nil),
            (.otherOrigin(top: "https://evil.example.net", frame: VaultConformancePage.topOrigin), .originMismatch, nil),
            (.otherOrigin(top: VaultConformancePage.topOrigin, frame: "https://evil.example.net"), .originMismatch, nil),
            (.otherOrigin(top: "http://login.example.com", frame: "http://login.example.com"), .originMismatch, nil),
            (.noWebArea, .originUnattested, nil),
            (.unverifiedApp, .appUnverified, nil),
            (.plainField, .fieldNotSecure, [.password]),
            (.shownField, .fieldUnmasked, nil),
            (.backgroundApp, .notVisible, nil),
            (.minimizedWindow, .notVisible, nil),
        ]
        for (page, code, fields) in cases {
            let (h, handle, executorID, fake) = try await Self.prepared(page: page)
            Self.expectRefusal(await h.fill(handle, fields: fields), code, in: h, executorID: executorID)
            #expect(code.isMisfill)
            #expect(!h.transport.callLog.contains("fill"), "\(code.rawValue) released a secret")
            #expect(h.transport.callLog.last == "cancel")
            #expect(await fake.fieldsSetCount() == 0)
        }
    }

    @Test("B7: a username fills a plain field; a password never does")
    func usernameIntoPlainField() async throws {
        let (h, handle, _, fake) = try await Self.prepared(page: .plainField)
        #expect(await h.fill(handle).filledFields == [.username], "the default for a plain field is the username")
        #expect(await fake.holds(B.username, in: .username), "the executor does not hold the username")
        #expect(h.transport.fillRequests.last?.submit == false, "a username fill does not submit by default")
        #expect(await h.fill(handle, fields: [.username, .password]).refusal == .fieldNotSecure)
        #expect(BrokerSentinels.leaks(h).isEmpty, "a sentinel leaked")
    }

    @Test("B8: outside the window and over the hourly rate refuse after the attestation")
    func limits() async throws {
        let window = VaultTimeWindow(weekdays: [1, 2, 3, 4, 5, 6, 7], startMinute: 60, endMinute: 120, timeZone: "UTC")
        let (h, handle, executorID, _) = try await Self.prepared { $0.limits.window = [window] }
        Self.expectRefusal(await h.fill(handle), .outsideWindow, in: h, executorID: executorID)
        #expect(h.transport.fillRequests.isEmpty)

        let (r, rHandle, rExecutorID, _) = try await Self.prepared { $0.limits.perHour = 1 }
        #expect(await r.fill(rHandle).filledFields == [.password])
        Self.expectRefusal(await r.fill(rHandle), .rateLimited, in: r, executorID: rExecutorID)
        #expect(r.transport.fillRequests.count == 1, "a refused fill used quota or released")
    }

    @Test("B8 under concurrency: of two fills racing for one slot, the earlier wins and the later is busy or rateLimited")
    func concurrentLimits() async throws {
        let cases: [(VaultFillRefusal, @Sendable (inout VaultEntry) -> Void)] = [
            (.busy, { $0.grant.mode = .perUse; $0.limits.concurrent = 1 }),
            (.rateLimited, { $0.grant.mode = .perUse; $0.limits.perHour = 1 }),
        ]
        for (code, edit) in cases {
            let (h, handle, executorID, _) = try await Self.prepared(edit)
            let gate = TestGate()
            h.approvals.waitOn(gate)
            let first = Task { await h.fill(handle) }
            #expect(await h.eventually { h.approvals.requests.count == 1 }, "the first fill never asked")
            Self.expectRefusal(await h.fill(handle), code, in: h, executorID: executorID)
            gate.open()
            #expect(await first.value.filledFields == [.password], "the first fill, \(code.rawValue)")
            #expect(h.transport.fillRequests.count == 1)
        }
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

    @Test("B9: allowAlways is one allow (the next fill asks again) and an edited input never retargets the fill")
    func approvalAnswers() async throws {
        let (h, handle, _, _) = try await Self.prepared(Self.perUse)
        h.approvals.answer(.allowAlways(.toolName), .allowAlways(.toolName))
        #expect(await h.fill(handle).filledFields == [.password])
        #expect(await h.fill(handle).filledFields == [.password])
        #expect(h.approvals.requests.count == 2, "an allowAlways answer was remembered")

        h.approvals.answer(
            .allow(updatedInput: .object(["workspaceID": .string(B.otherWorkspace), "ref": .string("element-9")])))
        #expect(await h.fill(handle).filledFields == [.password])
        #expect(h.transport.attestRequests.last?.target == B.target, "the fill was retargeted")
        #expect(h.transport.attestRequests.count == 3)
        #expect(h.transport.fillRequests.count == 3)
        #expect(BrokerSentinels.leaks(h).isEmpty, "a sentinel leaked")
    }

    @Test("Before sealing: a binding removed, a narrowed grant and Disable now during the approval wait stop the fill")
    func changesDuringApprovalWait() async throws {
        let base: @Sendable (inout VaultEntry) -> Void = {
            $0.grant.mode = .perUse
            $0.grant.minTier = .C
            $0.bindings = [
                .web(VaultWebBinding(host: "login.example.com")), .web(VaultWebBinding(host: "other.example.com")),
            ]
        }
        let cases: [(VaultFillRefusal, @Sendable (inout VaultEntry) -> Void)] = [
            (.originMismatch, { $0.bindings = [.web(VaultWebBinding(host: "other.example.com"))] }),
            (.executorNotAllowed, { $0.grant.devices = [F.relay.deviceID] }),
            (.executorNotAllowed, { $0.grant.minTier = .A }),
            (.grantDisabled, { $0.grant.mode = .disabled }),
        ]
        for (code, change) in cases {
            let (h, handle, executorID, fake) = try await Self.prepared(base)
            let narrowed = try B.entry(version: 2, msOffset: 2_000) {
                base(&$0)
                change(&$0)
            }
            let vault = h.vault
            h.approvals.whileWaiting { try? await vault.deliver(narrowed, from: F.macAuthor) }
            Self.expectRefusal(await h.fill(handle), code, in: h, executorID: executorID)
            #expect(await h.vault.effective()?.version == 2, "the narrowing did not apply (\(code.rawValue))")
            #expect(!h.transport.callLog.contains("fill"), "\(code.rawValue): sealed after a change during the wait")
            #expect(await fake.fieldsSetCount() == 0)
        }
    }

    @Test("B10: a bad receipt signature and an executor that does not set are executorFailed, audited as released")
    func executorFailed() async throws {
        for fault in [VaultFakeExecutor.Fault.receiptBadSignature, .refusesToSet] {
            let (h, handle, executorID, _) = try await Self.prepared(faults: [fault])
            Self.expectRefusal(await h.fill(handle), .executorFailed, in: h, executorID: executorID, released: true)
            #expect(h.transport.fillRequests.count == 1)
            #expect(h.drafts(.filled).isEmpty)
            #expect(!(await h.broker.isSuspended("session-alpha-0001")))
        }
    }

    @Test("B10: the receipt's elementChanged, watchTripped and notVisible are refusals, misfills for the first two")
    func receiptOutcomes() async throws {
        let cases: [(String, VaultFillRefusal)] = [
            (VaultConformancePage.OnSet.replaceElement, .elementChanged),
            (VaultConformancePage.OnSet.unmask, .watchTripped),
            (VaultConformancePage.OnSet.loseFocus, .notVisible),
        ]
        for (onSet, code) in cases {
            let (h, handle, executorID, _) = try await Self.prepared(page: VaultConformancePage.secureLogin.setting(onSet))
            Self.expectRefusal(await h.fill(handle), code, in: h, executorID: executorID, released: true)
            #expect(code.isMisfill)
            #expect(h.drafts(.filled).isEmpty)
        }
    }

    @Test("Order: a request failing B2 and B7 reports B2 and contacts no executor")
    func order() async throws {
        let (h, handle, _, fake) = try await Self.prepared(page: .plainField) { $0.grant.mode = .disabled }
        Self.expectRefusal(await h.fill(handle, fields: [.password]), .grantDisabled, in: h)
        #expect(h.transport.callLog.isEmpty)
        #expect(await fake.fieldsSetCount() == 0)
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

    @Test("Handles: another session's, a released lease's, a restarted broker's and a guessed handle decode to nothing")
    func handles() async throws {
        let (h, handle, _, _) = try await Self.prepared()
        let other = B.session("session-beta-0002", token: "lease-token-beta")
        let otherHandle = try #require(await h.handle(in: other))
        #expect(otherHandle != handle)
        #expect(handle.hasPrefix("vh1_") && handle.count == 30)
        Self.expectRefusal(await h.fill(handle, in: other), .entryUnavailable, in: h, entryID: nil, sessionID: "session-beta-0002")

        // The same session under a new lease token: the old handle names a token no call presents again.
        let renewed = B.session(token: "lease-token-alpha-2")
        Self.expectRefusal(await h.fill(handle, in: renewed), .entryUnavailable, in: h, entryID: nil)
        #expect(await h.fill(try #require(await h.handle(in: renewed)), in: renewed).filledFields == [.password])

        // A restarted broker over the same replicator and registry: every handle it gave before is void.
        let clock = h.vault.clock
        let monotonic = h.monotonic
        let restarted = VaultBroker(
            replicator: h.vault.replicator, registry: h.registry, transport: h.transport, approvals: nil,
            operatorHandoff: nil, macTrust: { _ in false }, audit: { _ in nil }, log: { _ in },
            nowMilliseconds: { clock.now }, monotonicNanoseconds: { monotonic.now }, allowsFakeExecutor: true,
            browsers: B.browsers)
        #expect(await restarted.fill(handle: handle, target: B.target, fields: nil, submit: nil, in: B.session())
            .refusal == .entryUnavailable)
        let fresh = try #require(await restarted.list(origin: nil, in: B.session()).first?.handle)
        #expect(fresh != handle)
        #expect(await restarted.fill(handle: fresh, target: B.target, fields: nil, submit: nil, in: B.session())
            .filledFields == [.password])
    }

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

    @Test("Breaker: one misfill in each of three sessions trips the entry key")
    func breakerEntryAcrossSessions() async throws {
        let (h, _, executorID, _) = try await Self.prepared(page: Self.evilPage)
        for index in 0..<3 {
            let session = B.session("session-many-000\(index)", token: "lease-token-many-\(index)")
            let handle = try #require(await h.handle(in: session))
            Self.expectRefusal(
                await h.fill(handle, in: session), .originMismatch, in: h, executorID: executorID,
                sessionID: "session-many-000\(index)")
            #expect(!(await h.broker.isSuspended("session-many-000\(index)")))
        }
        #expect(h.drafts(.breakerTripped).map { VaultFillAuditFields.breakerKeyValue($0.fields) } == ["entry"])
        let fresh = B.session("session-fresh-0009", token: "lease-token-fresh")
        let handle = try #require(await h.handle(in: fresh))
        Self.expectRefusal(await h.fill(handle, in: fresh), .vaultSuspended, in: h, sessionID: "session-fresh-0009")
    }

    @Test("Breaker: six misfills from one device across sessions and entries trip the device key")
    func breakerDevice() async throws {
        let h = BrokerHarness()
        let ids = [VaultTestData.uuid(201), VaultTestData.uuid(202), VaultTestData.uuid(203)]
        for (index, id) in ids.enumerated() {
            try await h.establish(try B.entry(id: id) { $0.label = "Sentinel login \(index + 1)" })
        }
        let fake = try await h.registerFake(page: Self.evilPage)
        let executorID = await fake.record.executorID
        let sessions = (1...4).map { B.session("session-dev-000\($0)", token: "lease-token-dev-\($0)") }
        let pairs = [(0, 0), (0, 1), (1, 2), (1, 0), (2, 1), (2, 2)]
        for (sessionIndex, entryIndex) in pairs {
            let session = sessions[sessionIndex]
            let handle = try #require(await h.handle("Sentinel login \(entryIndex + 1)", in: session))
            Self.expectRefusal(
                await h.fill(handle, in: session), .originMismatch, in: h, executorID: executorID,
                entryID: ids[entryIndex], sessionID: session.sessionID)
        }
        #expect(h.drafts(.breakerTripped).map { VaultFillAuditFields.breakerKeyValue($0.fields) } == ["device"])
        #expect(h.drafts(.breakerTripped).first?.reason == "6")
        #expect(h.logs.values.contains("vault: breaker tripped device receiver after 6 misfills"))

        let fourth = sessions[3]
        let handle = try #require(await h.handle("Sentinel login 1", in: fourth))
        Self.expectRefusal(await h.fill(handle, in: fourth), .vaultSuspended, in: h, entryID: nil, sessionID: fourth.sessionID)
        #expect(!(await h.broker.isSuspended(fourth.sessionID)))
        await h.broker.resumeDevice(B.brokerDevice.deviceID)
        Self.expectRefusal(
            await h.fill(handle, in: fourth), .originMismatch, in: h, executorID: executorID, entryID: ids[0],
            sessionID: fourth.sessionID)
    }

    @Test("Breaker: ending a session does not reset it, and refusals that are not misfills do not count")
    func breakerNotReset() async throws {
        let (h, handle, _, _) = try await Self.prepared(page: Self.evilPage)
        for _ in 0..<5 { _ = await h.fill("vh1_" + String(repeating: "b", count: 26)) }
        #expect(!(await h.broker.isSuspended("session-alpha-0001")), "a non-misfill counted")
        for _ in 0..<3 { _ = await h.fill(handle) }
        #expect(await h.broker.isSuspended("session-alpha-0001"))
        await h.broker.endSession("session-alpha-0001")
        let again = B.session(token: "lease-token-alpha-3")
        #expect(await h.broker.isSuspended("session-alpha-0001"))
        let items = await h.broker.list(origin: nil, in: again)
        #expect(items.first?.fillable == false)
        #expect(items.first?.notFillableReason == "vaultSuspended")
        Self.expectRefusal(await h.fill(try #require(items.first?.handle), in: again), .vaultSuspended, in: h, entryID: nil)
    }

    // MARK: Remote hosts

    @Test("Remote executor: refused executorNotAllowed by the fail-closed default, filled when host facts are given")
    func remoteExecutor() async throws {
        for withFacts in [false, true] {
            let h = withFacts
                ? BrokerHarness(hostFacts: { $0 == F.relay.deviceID ? F.relay.facts : nil })
                : BrokerHarness()
            try await h.establish(try B.entry())
            let relay = F.relay
            let remote = VaultExecutorRegistry(
                selfDeviceID: relay.deviceID, selfIsMac: true, store: VaultLocalStore(store: VaultCountingSecretStore()),
                sign: { try relay.identity.sign($0) })
            let fake = VaultFakeExecutor(hostDeviceID: relay.deviceID, workspaceID: B.workspace)
            let record = try await remote.register(fake)
            h.transport.addHost(relay.deviceID, remote)
            h.transport.route(B.workspace, to: relay.deviceID)
            let handle = try #require(await h.handle())
            let outcome = await h.fill(handle)
            if withFacts {
                #expect(outcome.filledFields == [.password])
                #expect(h.drafts(.filled).last?.executorHostDeviceID == relay.deviceID)
                #expect(await fake.holds(B.password, in: .password), "the remote executor does not hold the password")
            } else {
                Self.expectRefusal(outcome, .executorNotAllowed, in: h)
                #expect(h.logs.values.contains("vault: executor \(record.executorID.prefix(8)) refused reason unsigned"))
                #expect(!h.transport.callLog.contains("attest"))
            }
            #expect(BrokerSentinels.leaks(h).isEmpty, "a sentinel leaked")
        }
    }

    // MARK: TOTP

    @Test("A TOTP code is generated by the broker and filled into a one-time-code field; the seed never leaves")
    func totpFill() async throws {
        let (h, handle, _, fake) = try await Self.prepared(page: B.oneTimeCodeField)
        #expect(await h.fill(handle).filledFields == [.totp])
        let code = try #require(
            VaultTOTPGenerator.code(VaultTOTP(seedBase32: B.seed), atMilliseconds: h.vault.clock.now))
        #expect(await fake.holds(code, in: .totp), "the executor does not hold the current code")
        #expect(!(await fake.holds(B.seed, in: .totp)), "the seed reached the executor")
        #expect(BrokerSentinels.leaks(h).isEmpty, "a sentinel or the code leaked")
    }

    @Test("A TOTP code into a plain field without one-time-code is refused unless a password was just filled there")
    func totpAfterPassword() async throws {
        let h = BrokerHarness()
        try await h.establish(try B.entry())
        _ = try await h.registerFake(page: .plainField)
        let handle = try #require(await h.handle())
        #expect(await h.fill(handle, fields: [.totp]).refusal == .fieldNotSecure)
        #expect(BrokerSentinels.leaks(h).isEmpty, "a sentinel leaked")
    }

    // MARK: List

    @Test("The list: metadata only, cleaned labels, the named origin only, masked usernames, reasons")
    func list() async throws {
        let label = "<b>Work</b> `login` [x] {y} | #1 *star*\u{202E}evil\u{0007} " + String(repeating: "w", count: 100)
        let h = BrokerHarness()
        try await h.establish(try B.entry { $0.label = label })
        try await h.establish(try B.entry(id: VaultTestData.uuid(2)) {
            $0.label = "Disabled login"
            $0.grant.mode = .disabled
        })
        // A third entry only held here (a new entry not confirmed): not listed.
        try await h.vault.deliver(try B.entry(id: VaultTestData.uuid(3)) { $0.label = "Held login" }, from: F.macAuthor)
        let auditsBefore = h.audits.values.count

        let all = await h.broker.list(origin: nil, in: B.session())
        #expect(all.count == 2)
        let work = try #require(all.first { $0.label?.hasPrefix("bWork") == true })
        let expected = "bWork/b login x y 1 starevil " + String(repeating: "w", count: 35)
        #expect(work.label == expected)
        #expect(work.label?.count == 64)
        #expect(work.kind == "webLogin")
        #expect(work.origins.isEmpty, "the list named an origin the agent did not name (D2)")
        #expect(work.usernameHint == "s***@example.com")
        #expect(work.grant == "standing")
        #expect(work.fillable)
        let disabled = try #require(all.first { $0.label == "Disabled login" })
        #expect(!disabled.fillable)
        #expect(disabled.notFillableReason == "grantDisabled")
        #expect(disabled.grant == "disabled")
        #expect(!all.contains { $0.label == "Held login" })

        let named = await h.broker.list(origin: "https://LOGIN.example.com./account?next=1", in: B.session())
        #expect(named.count == 2)
        #expect(named.allSatisfy { $0.origins == ["https://login.example.com"] })
        #expect(await h.broker.list(origin: "https://other.example.net", in: B.session()).isEmpty)
        #expect(await h.broker.list(origin: "not an origin", in: B.session()).isEmpty)
        #expect(await h.broker.list(origin: nil, in: B.session(token: "")).isEmpty)
        #expect(h.audits.values.count == auditsBefore, "listing wrote an audit event")
        #expect(BrokerSentinels.leaks(h, values: [all, named]).isEmpty, "a sentinel leaked")
    }

    // MARK: Operator handoff

    @Test("Operator handoff: the prompt is the broker's, the reason is cleaned and capped, and neither is logged")
    func operatorHandoff() async throws {
        let (h, handle, _, _) = try await Self.prepared()
        let reason = "Please \u{202E}log\u{0007} in <now> `x` [y] |z|\n\n  " + String(repeating: "\u{E9}", count: 200)
        let outcome = await h.broker.requestOperator(handle: handle, target: B.target, reason: reason, in: B.session())
        guard case .handedToOperator(let seq) = outcome else {
            Issue.record("the handoff was refused")
            return
        }
        #expect(seq != nil)
        let handoff = try #require(h.operators.handoffs.first)
        #expect(handoff.workspaceID == B.workspace)
        let cleaned = "Please log in now x y z " + String(repeating: "\u{E9}", count: 68)
        #expect(handoff.prompt == "Log in to Sentinel login on https://login.example.com\nReason given by the agent: " + cleaned)
        #expect(cleaned.utf8.count == 160)
        let draft = try #require(h.drafts(.fillHandedToOperator).first)
        #expect(draft.reason == nil)
        #expect(draft.fields == nil)
        #expect(draft.entryID == F.entryID)
        #expect(h.logs.values.contains("vault: handed to operator entry \(h.vault.id8) session session-"))
        #expect(!h.logs.values.contains { $0.contains("Please") }, "the reason reached a log line")
        #expect(!h.audits.values.contains { String(describing: $0).contains("Please") }, "the reason reached an audit draft")

        // Without a handle; outside the session's workspaces; with no one to hand to.
        _ = await h.broker.requestOperator(handle: nil, target: B.target, reason: "", in: B.session())
        #expect(h.operators.handoffs.last?.prompt == "Log in")
        let outside = await h.broker.requestOperator(
            handle: handle, target: VaultFillTarget(workspaceID: B.otherWorkspace), reason: "r", in: B.session())
        Self.expectRefusal(outside, .workspaceNotAllowed, in: h)
        h.operators.accepts(false)
        Self.expectRefusal(
            await h.broker.requestOperator(handle: handle, target: B.target, reason: "r", in: B.session()),
            .executorUnreachable, in: h)
        #expect(h.transport.callLog.isEmpty, "a handoff contacted the executor side")
    }

    // MARK: Audit

    @Test("Refusal events are limited per session: ten, then one summary with the suppressed count")
    func refusalRateLimit() async throws {
        let (h, _, _, _) = try await Self.prepared()
        let guess = "vh1_" + String(repeating: "c", count: 26)
        for _ in 0..<12 { _ = await h.fill(guess) }
        #expect(h.drafts(.fillRefused).count == 10)
        h.vault.clock.advance(VaultBreaker.windowMilliseconds)
        _ = await h.fill(guess)
        let refused = h.drafts(.fillRefused)
        #expect(refused.count == 12)
        let summary = refused[10]
        #expect(summary.reason == "rateLimited")
        #expect(summary.fields?.contains("suppressed=2") == true)
        #expect(summary.fields?.contains("fillRefused=2") == true)
        #expect(refused[11].reason == "entryUnavailable")
        #expect(h.logs.values.contains("vault: refused entry - session session- reason rateLimited suppressed 2"))

        for _ in 0..<10 { _ = await h.fill(guess) }
        await h.broker.endSession("session-alpha-0001")
        #expect(h.drafts(.fillRefused).last?.fields?.contains("suppressed=1") == true)
    }

    @Test("A filled event is never suppressed by the refusal window")
    func filledNeverSuppressed() async throws {
        let (h, handle, _, _) = try await Self.prepared()
        for _ in 0..<15 { _ = await h.fill("vh1_" + String(repeating: "d", count: 26)) }
        #expect(await h.fill(handle).filledFields == [.password])
        #expect(h.drafts(.filled).count == 1)
    }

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

    @Test("F5: the requesting device's allowance caps what new sessions add to the audit")
    func deviceAuditCap() async throws {
        let (h, _, _, _) = try await Self.prepared()
        let junk = "vh1_" + String(repeating: "f", count: 26)
        for index in 0..<4 {
            let session = B.session("session-flood-000\(index)", token: "lease-token-flood-\(index)")
            for _ in 0..<10 { _ = await h.fill(junk, in: session) }
        }
        #expect(h.drafts(.fillRefused).count == 30, "every session brought a fresh allowance")
        await h.broker.endSession("session-flood-0003")
        let summary = try #require(h.drafts(.fillRefused).last)
        #expect(summary.reason == "rateLimited")
        #expect(summary.sessionID == "session-flood-0003")
        #expect(summary.fields?.contains("suppressed=10") == true)
        #expect(summary.fields?.contains("fillRefused=10") == true)
        #expect(BrokerSentinels.leaks(h).isEmpty, "a sentinel leaked")
    }

    @Test("F5: after two denials in the window no card is raised and the fill is refused rateLimited")
    func denialsStopCards() async throws {
        let (h, handle, executorID, _) = try await Self.prepared(Self.perUse)
        h.approvals.answer(.deny(reason: nil), .deny(reason: nil))
        for _ in 0..<2 { Self.expectRefusal(await h.fill(handle), .approvalDenied, in: h, executorID: executorID) }
        Self.expectRefusal(await h.fill(handle), .rateLimited, in: h, executorID: executorID)
        #expect(h.approvals.requests.count == 2, "a card was raised after two denials")
        #expect(h.drafts(.fillApprovalRequested).count == 2)
        #expect(h.logs.values.contains("vault: approval not asked entry \(h.vault.id8) session session- after denials"))

        // New sessions on the same device: two more denials make four for the device. The device's count stops the
        // cards of a session that was itself denied (owner decision of 2026-11-14), not of one that was not: gamma has
        // no denial, so it is asked, and its first denial puts it under the device's cap too.
        let beta = B.session("session-beta-0002", token: "lease-token-beta")
        let betaHandle = try #require(await h.handle(in: beta))
        h.approvals.answer(.deny(reason: nil), .deny(reason: nil))
        for _ in 0..<2 {
            Self.expectRefusal(
                await h.fill(betaHandle, in: beta), .approvalDenied, in: h, executorID: executorID,
                sessionID: beta.sessionID)
        }
        let gamma = B.session("session-gamma-0003", token: "lease-token-gamma")
        let gammaHandle = try #require(await h.handle(in: gamma))
        h.approvals.answer(.deny(reason: nil))
        Self.expectRefusal(
            await h.fill(gammaHandle, in: gamma), .approvalDenied, in: h, executorID: executorID,
            sessionID: gamma.sessionID)
        #expect(h.approvals.requests.count == 5, "a session with no denial of its own was not asked")
        Self.expectRefusal(
            await h.fill(gammaHandle, in: gamma), .rateLimited, in: h, executorID: executorID, sessionID: gamma.sessionID)
        #expect(h.approvals.requests.count == 5)

        // When the window has passed, the person is asked again.
        h.vault.clock.advance(VaultBreaker.windowMilliseconds)
        #expect(await h.fill(handle).filledFields == [.password])
        #expect(h.approvals.requests.count == 6)
    }

    @Test("F5: two sessions with two denials each do not stop the cards of a session with none")
    func deviceCapSparesOtherSessions() async throws {
        let (h, handle, executorID, _) = try await Self.prepared(Self.perUse)
        let sessions = [
            B.session("session-one-0001", token: "lease-token-one"), B.session("session-two-0002", token: "lease-token-two"),
        ]
        for session in sessions {
            let own = try #require(await h.handle(in: session))
            h.approvals.answer(.deny(reason: nil), .deny(reason: nil))
            for _ in 0..<2 {
                Self.expectRefusal(
                    await h.fill(own, in: session), .approvalDenied, in: h, executorID: executorID,
                    sessionID: session.sessionID)
            }
            Self.expectRefusal(
                await h.fill(own, in: session), .rateLimited, in: h, executorID: executorID, sessionID: session.sessionID)
        }
        #expect(h.approvals.requests.count == 4)
        // Four denials for the device. A third session, and a fourth, are still asked.
        #expect(await h.fill(handle).filledFields == [.password], "the device-wide cap stopped a session with no denial")
        let other = B.session("session-three-0003", token: "lease-token-three")
        let otherHandle = try #require(await h.handle(in: other))
        #expect(await h.fill(otherHandle, in: other).filledFields == [.password])
        #expect(h.approvals.requests.count == 6)
        #expect(BrokerSentinels.leaks(h).isEmpty, "a sentinel leaked")
    }

    @Test("F5: fresh sessions denied one after another reach the device's ceiling, and then no session is asked, until the window passes")
    func deviceCeilingStopsFreshSessions() async throws {
        let (h, _, executorID, _) = try await Self.prepared(Self.perUse)
        func fresh(_ number: Int) -> VaultSessionContext {
            B.session("session-fresh-\(number)", token: "lease-token-fresh-\(number)")
        }
        func handle(_ session: VaultSessionContext) async throws -> String {
            try #require(await h.handle(in: session))
        }
        func denied(_ session: VaultSessionContext, handle: String) async {
            h.approvals.answer(.deny(reason: nil))
            Self.expectRefusal(
                await h.fill(handle, in: session), .approvalDenied, in: h, executorID: executorID,
                sessionID: session.sessionID)
        }
        let ceiling = VaultBroker.deniedApprovalsDeviceCeiling
        #expect(ceiling == 2 * VaultBroker.deniedApprovalsPerDevice)
        #expect(ceiling == 8, "the numbers of this test assume a ceiling of eight")

        // Two fresh sessions, two denials each: four for the device, at the per-device level (which stops only a session
        // that has a denial of its own).
        for number in 0..<2 {
            let session = fresh(number)
            let own = try await handle(session)
            await denied(session, handle: own)
            await denied(session, handle: own)
        }
        #expect(h.approvals.requests.count == 4)
        // A third session with no denial of its own is still asked: its denial is the fifth. Its second request is
        // stopped (a denial of its own and four or more for the device), so each further session gets one denial.
        let third = fresh(2)
        let thirdHandle = try await handle(third)
        await denied(third, handle: thirdHandle)
        #expect(h.approvals.requests.count == 5)
        let fourth = fresh(3)
        let fourthHandle = try await handle(fourth)
        await denied(fourth, handle: fourthHandle)
        #expect(h.approvals.requests.count == 6)
        let fifth = fresh(4)
        let fifthHandle = try await handle(fifth)
        await denied(fifth, handle: fifthHandle)
        #expect(h.approvals.requests.count == 7)
        let seventh = fresh(6)
        let seventhHandle = try await handle(seventh)
        await denied(seventh, handle: seventhHandle)
        #expect(h.approvals.requests.count == 8, "a session with no denial of its own was not asked below the ceiling")

        // At the ceiling nobody is given a card: not a session that has never been asked, and not one that has.
        let sixth = fresh(5)
        let sixthHandle = try await handle(sixth)
        Self.expectRefusal(
            await h.fill(sixthHandle, in: sixth), .rateLimited, in: h, executorID: executorID, sessionID: sixth.sessionID)
        Self.expectRefusal(
            await h.fill(sixthHandle, in: sixth), .rateLimited, in: h, executorID: executorID, sessionID: sixth.sessionID)
        #expect(h.approvals.requests.count == 8, "a card was raised at the ceiling")
        #expect(h.drafts(.fillApprovalRequested).count == 8)
        #expect(h.logs.values.contains("vault: approval not asked entry \(h.vault.id8) session session- after denials"))
        // A session that was denied twice itself is stopped too, as before.
        let first = fresh(0)
        let firstHandle = try await handle(first)
        Self.expectRefusal(
            await h.fill(firstHandle, in: first), .rateLimited, in: h, executorID: executorID,
            sessionID: first.sessionID)
        #expect(h.approvals.requests.count == 8)
        #expect(!h.transport.callLog.contains("fill"))

        // Once the window has moved on, the next session is asked again.
        h.vault.clock.advance(VaultBreaker.windowMilliseconds)
        #expect(await h.fill(sixthHandle, in: sixth).filledFields == [.password])
        #expect(h.approvals.requests.count == 9, "no card was raised after the window passed")
        #expect(BrokerSentinels.leaks(h).isEmpty, "a sentinel leaked")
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

    @Test("Q22: a broker built with the default browser list refuses the fake's honest page appUnverified")
    func productionBrowsersRefuseTheFake() async throws {
        #expect(!VaultBrowserAllowlist.production.rules.contains(B.fakeBrowser), "the fake browser is in production")
        let h = BrokerHarness(browsers: nil)
        try await h.establish(try B.entry())
        let fake = try await h.registerFake()
        let executorID = await fake.record.executorID
        let handle = try #require(await h.handle())
        Self.expectRefusal(await h.fill(handle), .appUnverified, in: h, executorID: executorID)
        #expect(!h.transport.callLog.contains("fill"), "an app off the list received a secret")
        #expect(await fake.fieldsSetCount() == 0)
    }

    @Test("Q22: a macOS app binding with no team ID is refused unless the app is an Apple platform binary")
    func appBindingWithoutTeam() async throws {
        let (h, handle, executorID, fake) = try await Self.prepared(page: .noWebArea) {
            $0.bindings = [
                .web(VaultWebBinding(host: "login.example.com")),
                .appMacOS(bundleID: "com.example.fakebrowser", teamID: nil),
            ]
        }
        Self.expectRefusal(await h.fill(handle), .appUnverified, in: h, executorID: executorID)
        #expect(!h.transport.callLog.contains("fill"))
        #expect(await fake.fieldsSetCount() == 0)
    }

    @Test("D1: aims outside the session suspend that session, never the entry or the device")
    func aimsOutsideSession() async throws {
        let (h, _, _, _) = try await Self.prepared()
        for index in 0..<2 {
            let session = B.session("session-aim-000\(index)", token: "lease-token-aim-\(index)")
            let handle = try #require(await h.handle(in: session))
            for _ in 0..<3 {
                Self.expectRefusal(
                    await h.fill(handle, in: session, target: VaultFillTarget(workspaceID: B.otherWorkspace)),
                    .workspaceNotAllowed, in: h, sessionID: session.sessionID)
            }
            #expect(await h.broker.isSuspended(session.sessionID))
        }
        #expect(h.drafts(.breakerTripped).map { VaultFillAuditFields.breakerKeyValue($0.fields) } == ["session", "session"])
        let clean = B.session("session-clean-0009", token: "lease-token-clean")
        let handle = try #require(await h.handle(in: clean))
        #expect(await h.fill(handle, in: clean).filledFields == [.password], "the entry or the device was suspended")
    }

    @Test("D1: an entry suspension lifts by itself 30 minutes after it tripped, with a breakerResumed event")
    func entrySuspensionExpires() async throws {
        let (h, _, executorID, _) = try await Self.prepared(page: Self.evilPage)
        for index in 0..<3 {
            let session = B.session("session-many-000\(index)", token: "lease-token-many-\(index)")
            let handle = try #require(await h.handle(in: session))
            _ = await h.fill(handle, in: session)
        }
        #expect(h.drafts(.breakerTripped).map { VaultFillAuditFields.breakerKeyValue($0.fields) } == ["entry"])
        let fresh = B.session("session-fresh-0009", token: "lease-token-fresh")
        let handle = try #require(await h.handle(in: fresh))

        // The expiry runs on the broker's monotonic clock (the wall clock is not touched here).
        h.monotonic.advance(VaultBreaker.tripExpiryNanoseconds - 60_000_000_000)
        Self.expectRefusal(await h.fill(handle, in: fresh), .vaultSuspended, in: h, sessionID: fresh.sessionID)
        #expect(h.drafts(.breakerResumed).isEmpty)

        h.monotonic.advance(60_000_000_000)
        Self.expectRefusal(
            await h.fill(handle, in: fresh), .originMismatch, in: h, executorID: executorID, sessionID: fresh.sessionID)
        let resumed = try #require(h.drafts(.breakerResumed).first)
        #expect(resumed.reason == "expired")
        #expect(resumed.entryID == F.entryID)
        #expect(VaultFillAuditFields.breakerKeyValue(resumed.fields) == "entry")
        #expect(h.drafts(.breakerResumed).count == 1)
        #expect(h.logs.values.contains("vault: breaker resumed entry \(h.vault.id8) expired"))
    }

    @Test("D2: the list offers only entries this product may use, and an origin only when the agent names one")
    func listOnlyUsable() async throws {
        let h = BrokerHarness()
        try await h.establish(try B.entry())
        try await h.establish(try B.entry(id: VaultTestData.uuid(11)) {
            $0.label = "Other product"
            $0.grant.products = ["another-product"]
        })
        try await h.establish(try B.entry(id: VaultTestData.uuid(12)) {
            $0.label = "Relay only"
            $0.grant.devices = [F.relay.deviceID]
        })
        try await h.establish(try B.entry(id: VaultTestData.uuid(13)) {
            $0.label = "Elsewhere"
            $0.bindings = [.web(VaultWebBinding(host: "other.example.org"))]
        })

        let all = await h.broker.list(origin: nil, in: B.session())
        #expect(Set(all.compactMap(\.label)) == ["Sentinel login", "Elsewhere"])
        #expect(all.allSatisfy { $0.origins.isEmpty }, "the list named an origin the agent did not name")

        let named = await h.broker.list(origin: "https://login.example.com/signin", in: B.session())
        #expect(named.map(\.label) == ["Sentinel login"])
        #expect(named.first?.origins == ["https://login.example.com"])
        let other = await h.broker.list(origin: "https://other.example.org", in: B.session())
        #expect(other.map(\.label) == ["Elsewhere"])
        #expect(other.first?.origins == ["https://other.example.org"])

        let theirs = await h.broker.list(origin: nil, in: B.session(product: "another-product"))
        #expect(theirs.contains { $0.label == "Other product" })
        #expect(!theirs.contains { $0.label == "Relay only" })
        let noProduct = await h.broker.list(origin: nil, in: B.session(product: nil))
        #expect(!noProduct.contains { $0.label == "Other product" })
        #expect(BrokerSentinels.leaks(h, values: [all, named, other, theirs]).isEmpty, "a sentinel leaked")
    }

    @Test("D3: after an approval slower than 10 s the page is attested again before sealing; a changed field refuses")
    func slowApprovalSecondLook() async throws {
        // Within 10 s: one attestation.
        let (q, qHandle, _, _) = try await Self.prepared(Self.perUse)
        let qClock = q.monotonic
        q.approvals.whileWaiting { qClock.advance(9_000_000_000) }
        #expect(await q.fill(qHandle).filledFields == [.password])
        #expect(q.transport.attestRequests.count == 1)

        // Slower, page unchanged: the first nonce is cancelled, a second attestation is taken, and the fill is sealed
        // to it.
        let (h, handle, _, fake) = try await Self.prepared(Self.perUse)
        let clock = h.monotonic
        h.approvals.whileWaiting { clock.advance(11_000_000_000) }
        #expect(await h.fill(handle).filledFields == [.password])
        #expect(h.transport.callLog == ["hostFor", "executors", "attest", "cancel", "attest", "fill"])
        let nonces = h.transport.attestRequests.map(\.nonce)
        #expect(nonces.count == 2 && nonces.first != nonces.last)
        #expect(await fake.holds(B.password, in: .password))
        #expect(h.logs.values.contains("vault: second look entry \(h.vault.id8) session session-"))

        // Slower, and the field was replaced meanwhile: elementChanged, nothing sealed.
        let (c, cHandle, cExecutorID, cFake) = try await Self.prepared(Self.perUse)
        let cClock = c.monotonic
        c.approvals.whileWaiting {
            cClock.advance(11_000_000_000)
            await cFake.replaceElement()
        }
        Self.expectRefusal(await c.fill(cHandle), .elementChanged, in: c, executorID: cExecutorID)
        #expect(c.drafts(.fillApproved).count == 1)
        #expect(c.transport.attestRequests.count == 2)
        #expect(!c.transport.callLog.contains("fill"), "a changed field received a secret")
        #expect(await cFake.fieldsSetCount() == 0)
    }

    @Test("F3: a session that ends while the person decides is not filled, whatever the answer")
    func sessionEndedDuringApproval() async throws {
        let (h, handle, executorID, fake) = try await Self.prepared(Self.perUse)
        let broker = h.broker
        h.approvals.whileWaiting { await broker.endSession("session-alpha-0001") }
        Self.expectRefusal(await h.fill(handle), .entryUnavailable, in: h, executorID: executorID)
        #expect(h.drafts(.fillApproved).count == 1)
        #expect(!h.transport.callLog.contains("fill"), "an ended session was filled")
        #expect(await fake.fieldsSetCount() == 0)

        // A fill that begins after the end, under a later lease, is not affected.
        h.approvals.whileWaiting(nil)
        let later = B.session(token: "lease-token-alpha-4")
        let laterHandle = try #require(await h.handle(in: later))
        #expect(await h.fill(laterHandle, in: later).filledFields == [.password])
    }

    @Test("Before sealing: the breaker tripping during the approval wait refuses vaultSuspended")
    func breakerTripsDuringApprovalWait() async throws {
        let (h, handle, executorID, fake) = try await Self.prepared(Self.perUse)
        let broker = h.broker
        h.approvals.whileWaiting {
            for _ in 0..<3 {
                _ = await broker.fill(
                    handle: handle, target: VaultFillTarget(workspaceID: BrokerFixture.otherWorkspace), fields: nil,
                    submit: nil, in: BrokerFixture.session())
            }
        }
        Self.expectRefusal(await h.fill(handle), .vaultSuspended, in: h, executorID: executorID)
        #expect(await h.broker.isSuspended("session-alpha-0001"))
        #expect(!h.transport.callLog.contains("fill"), "a suspended session was filled")
        #expect(await fake.fieldsSetCount() == 0)
    }

    @Test("Before sealing: an executor revoked during the approval wait refuses executorNotAllowed")
    func executorRevokedDuringApprovalWait() async throws {
        let (h, handle, executorID, fake) = try await Self.prepared(Self.perUse)
        let registry = h.registry
        h.approvals.whileWaiting { try? await registry.revoke(executorID) }
        Self.expectRefusal(await h.fill(handle), .executorNotAllowed, in: h, executorID: executorID)
        #expect(!h.transport.callLog.contains("fill"), "a revoked executor received a secret")
        #expect(await fake.fieldsSetCount() == 0)
    }

    @Test("F10: a refusal before sealing caused by the owner's change during the wait is not a misfill")
    func ownerChangeIsNotAMisfill() async throws {
        let base: @Sendable (inout VaultEntry) -> Void = {
            $0.grant.mode = .perUse
            $0.bindings = [
                .web(VaultWebBinding(host: "login.example.com")), .web(VaultWebBinding(host: "other.example.com")),
            ]
        }
        let (h, handle, executorID, _) = try await Self.prepared(base)
        for _ in 0..<2 {
            Self.expectRefusal(
                await h.fill(handle, target: VaultFillTarget(workspaceID: B.otherWorkspace)), .workspaceNotAllowed, in: h)
        }
        let narrowed = try B.entry(version: 2, msOffset: 2_000) {
            base(&$0)
            $0.bindings = [.web(VaultWebBinding(host: "other.example.com"))]
        }
        let vault = h.vault
        h.approvals.whileWaiting { try? await vault.deliver(narrowed, from: F.macAuthor) }
        Self.expectRefusal(await h.fill(handle), .originMismatch, in: h, executorID: executorID)
        #expect(!(await h.broker.isSuspended("session-alpha-0001")), "the owner's change counted as a misfill")
        #expect(h.drafts(.breakerTripped).isEmpty)
    }

    // MARK: The second look is checked as it stands

    /// A per-use entry whose approval takes 11 s (so the second look happens) and whose first attestation passed.
    static func slowApproval(
        _ h: BrokerHarness
    ) {
        let clock = h.monotonic
        h.approvals.whileWaiting { clock.advance(11_000_000_000) }
    }

    @Test("D3: a change that arrives during the second attestation stops the fill, with nothing sealed")
    func changesDuringSecondAttestation() async throws {
        let base: @Sendable (inout VaultEntry) -> Void = {
            $0.grant.mode = .perUse
            $0.grant.minTier = .C
            $0.bindings = [
                .web(VaultWebBinding(host: "login.example.com")), .web(VaultWebBinding(host: "other.example.com")),
            ]
        }
        let cases: [(VaultFillRefusal, @Sendable (inout VaultEntry) -> Void)] = [
            (.originMismatch, { $0.bindings = [.web(VaultWebBinding(host: "other.example.com"))] }),
            (.executorNotAllowed, { $0.grant.devices = [F.relay.deviceID] }),
            (.executorNotAllowed, { $0.grant.minTier = .A }),
            (.grantDisabled, { $0.grant.mode = .disabled }),
        ]
        for (code, change) in cases {
            let (h, handle, executorID, fake) = try await Self.prepared(base)
            let narrowed = try B.entry(version: 2, msOffset: 2_000) {
                base(&$0)
                change(&$0)
            }
            let vault = h.vault
            Self.slowApproval(h)
            h.transport.during(attestation: 2) { try? await vault.deliver(narrowed, from: F.macAuthor) }
            Self.expectRefusal(await h.fill(handle), code, in: h, executorID: executorID)
            #expect(await h.vault.effective()?.version == 2, "the narrowing did not apply (\(code.rawValue))")
            #expect(h.transport.attestRequests.count == 2, "the second look did not happen (\(code.rawValue))")
            #expect(!h.transport.callLog.contains("fill"), "\(code.rawValue): sealed after a change in the second look")
            #expect(h.transport.callLog.last == "cancel", "the second nonce was not cancelled (\(code.rawValue))")
            #expect(await fake.fieldsSetCount() == 0)
            #expect(h.drafts(.fillApproved).count == 1)
            #expect(!(await h.broker.isSuspended("session-alpha-0001")), "a change in the second look was a misfill")
        }
    }

    @Test("D3: an executor revoked or the vault turned off during the second attestation stop the fill")
    func hostChangesDuringSecondAttestation() async throws {
        enum Change: CaseIterable { case revoked, disabled }
        for change in Change.allCases {
            let (h, handle, executorID, fake) = try await Self.prepared(Self.perUse)
            let registry = h.registry
            let broker = h.broker
            Self.slowApproval(h)
            let expected: VaultFillRefusal
            switch change {
            case .revoked:
                expected = .executorNotAllowed
                h.transport.during(attestation: 2) { try? await registry.revoke(executorID) }
            case .disabled:
                expected = .vaultDisabled
                h.transport.during(attestation: 2) { await broker.setEnabled(false) }
            }
            Self.expectRefusal(await h.fill(handle), expected, in: h, executorID: executorID)
            #expect(h.transport.attestRequests.count == 2, "the second look did not happen (\(expected.rawValue))")
            #expect(!h.transport.callLog.contains("fill"), "\(expected.rawValue): sealed after a change in the second look")
            #expect(await fake.fieldsSetCount() == 0)
            #expect(BrokerSentinels.leaks(h).isEmpty, "a sentinel leaked")
        }
    }

    @Test("D3: after a slow approval a changed page refuses and counts toward no suspension; on the fast path it counts")
    func slowChangeIsNotAMisfill() async throws {
        let (h, handle, executorID, fake) = try await Self.prepared(Self.perUse)
        let clock = h.monotonic
        h.approvals.whileWaiting {
            clock.advance(11_000_000_000)
            await fake.replaceElement()
        }
        // Four changes: more than the entry's limit (3), and the session's.
        for _ in 0..<4 {
            Self.expectRefusal(await h.fill(handle), .elementChanged, in: h, executorID: executorID)
        }
        #expect(!(await h.broker.isSuspended("session-alpha-0001")), "a page that changed after a slow approval counted")
        #expect(h.drafts(.breakerTripped).isEmpty)
        #expect(!h.transport.callLog.contains("fill"))

        // The same change seen by the receipt on the first path (the element replaced during the set) is counted.
        let (f, fHandle, fExecutorID, _) = try await Self.prepared(
            page: VaultConformancePage.secureLogin.setting(VaultConformancePage.OnSet.replaceElement))
        for _ in 0..<3 {
            Self.expectRefusal(await f.fill(fHandle), .elementChanged, in: f, executorID: fExecutorID, released: true)
        }
        #expect(await f.broker.isSuspended("session-alpha-0001"), "a changed element on the first path was not counted")
        #expect(f.drafts(.breakerTripped).contains { VaultFillAuditFields.breakerKeyValue($0.fields) == "session" })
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

    @Test("Before sealing: an entry that does not change during the last check's waits is still filled")
    func unchangedDuringTheLastCheck() async throws {
        for path in SealPath.allCases {
            for (seam, call) in Self.lastCheckSeams {
                let place = "\(path) \(seam)"
                let (h, handle, _, fake) = try await Self.prepared { path.edit(&$0) }
                if path == .afterSecondAttestation { Self.slowApproval(h) }
                h.waits.during(seam, call: call) {}
                #expect(await h.fill(handle).filledFields == [.password], "an unchanged entry was refused (\(place))")
                #expect(h.waits.fired(seam), "the wait was not reached (\(place))")
                #expect(h.transport.fillRequests.count == 1)
                #expect(h.transport.fillRequests.first?.entryVersion == 1)
                #expect(await fake.holds(B.password, in: .password), "the executor does not hold the password (\(place))")
                #expect(BrokerSentinels.leaks(h).isEmpty, "a sentinel leaked (\(place))")
            }
        }
    }

    // MARK: The audit after the send, the approval event, the tables, the clocks

    @Test("A sink that writes nothing after the send leaves one log line: kind, IDs and stage, no content")
    func auditNotWrittenAfterRelease() async throws {
        // A filled event.
        let (h, handle, _, _) = try await Self.prepared()
        h.auditFaults.fail(.filled)
        let filled = await h.fill(handle)
        #expect(filled.filledFields == [.password])
        if case .filled(_, let seq) = filled { #expect(seq == nil) }
        #expect(h.logs.values.contains("vault: audit not written entry \(h.vault.id8) session session- kind filled released"))

        // A refusal after the send, the receipt in hand (a bad signature): released.
        let (r, rHandle, _, _) = try await Self.prepared(faults: [.receiptBadSignature])
        r.auditFaults.fail(.fillRefused)
        #expect(await r.fill(rHandle).refusal == .executorFailed)
        #expect(r.logs.values.contains(
            "vault: audit not written entry \(r.vault.id8) session session- kind fillRefused released"))

        // A send that returned nothing: possibly released.
        let (l, lHandle, _, _) = try await Self.prepared()
        l.transport.losesReceipts(true)
        l.auditFaults.fail(.fillRefused)
        #expect(await l.fill(lHandle).refusal == .executorFailed)
        #expect(l.logs.values.contains(
            "vault: audit not written entry \(l.vault.id8) session session- kind fillRefused possibly released"))

        // A refusal before the send is not in this class, whatever the sink does with it.
        let (c, cHandle, _, _) = try await Self.prepared { $0.grant.mode = .disabled }
        c.auditFaults.fail(.fillRefused)
        #expect(await c.fill(cHandle).refusal == .grantDisabled)
        #expect(!c.logs.values.contains { $0.hasPrefix("vault: audit not written") })

        for harness in [h, r, l, c] {
            #expect(BrokerSentinels.leaks(harness).isEmpty, "a sentinel leaked")
        }
    }

    @Test("fillApprovalRequested is written for every card raised, even past the audit window's allowance")
    func approvalRequestedNeverSuppressed() async throws {
        let (h, handle, _, _) = try await Self.prepared(Self.perUse)
        let cards = VaultBroker.approvalEventsPerWindow + 2
        for _ in 0..<cards { #expect(await h.fill(handle).filledFields == [.password]) }
        #expect(h.approvals.requests.count == cards)
        #expect(h.drafts(.fillApprovalRequested).count == cards, "a raised card has no request on the feed")
        #expect(h.drafts(.fillApproved).count == cards)
        #expect(
            !h.drafts(.fillRefused).contains { ($0.fields ?? []).contains { $0.hasPrefix("fillApprovalRequested=") } },
            "a summary counted approval requests as suppressed")

        // Denials too: each denied card has its request, and the denial cap stops the next card instead.
        let (d, dHandle, dExecutorID, _) = try await Self.prepared(Self.perUse)
        d.approvals.answer(.deny(reason: nil), .deny(reason: nil))
        for _ in 0..<2 { _ = await d.fill(dHandle) }
        Self.expectRefusal(await d.fill(dHandle), .rateLimited, in: d, executorID: dExecutorID)
        #expect(d.drafts(.fillApprovalRequested).count == 2)
        #expect(d.drafts(.fillDenied).count == 2)
    }

    @Test("The table of ended sessions is bounded: an end is kept only while a fill of that session is in flight")
    func endedSessionsAreBounded() async throws {
        let (h, handle, executorID, _) = try await Self.prepared(Self.perUse)
        for index in 0..<100 { await h.broker.endSession("session-gone-\(index)") }
        #expect(await h.broker.rememberedSessionEnds == 0, "an end with no fill in flight was kept")

        let gate = TestGate()
        h.approvals.waitOn(gate)
        let running = Task { await h.fill(handle) }
        #expect(await h.eventually { h.approvals.requests.count == 1 }, "the fill never asked")
        await h.broker.endSession("session-alpha-0001")
        #expect(await h.broker.rememberedSessionEnds == 1, "the end of a session with a fill in flight was dropped")
        gate.open()
        Self.expectRefusal(await running.value, .entryUnavailable, in: h, executorID: executorID)
        #expect(await h.broker.rememberedSessionEnds == 0, "the end was kept after the last fill returned")

        // A fill under a later lease is not affected.
        let later = B.session(token: "lease-token-alpha-6")
        let laterHandle = try #require(await h.handle(in: later))
        #expect(await h.fill(laterHandle, in: later).filledFields == [.password])
        #expect(await h.broker.rememberedSessionEnds == 0)
    }

    @Test("D1: the 30-minute expiry follows the monotonic clock; a wall clock set back or forward changes nothing")
    func expiryIgnoresTheWallClock() async throws {
        func tripped() async throws -> (h: BrokerHarness, fresh: VaultSessionContext, handle: String, executorID: String) {
            let (h, _, executorID, _) = try await Self.prepared(page: Self.evilPage)
            for index in 0..<3 {
                let session = B.session("session-many-000\(index)", token: "lease-token-many-\(index)")
                let handle = try #require(await h.handle(in: session))
                _ = await h.fill(handle, in: session)
            }
            #expect(h.drafts(.breakerTripped).map { VaultFillAuditFields.breakerKeyValue($0.fields) } == ["entry"])
            let fresh = B.session("session-fresh-0009", token: "lease-token-fresh")
            return (h, fresh, try #require(await h.handle(in: fresh)), executorID)
        }
        let minute: UInt64 = 60_000_000_000
        let hours: Int64 = 3_600_000

        // The wall clock set back two hours would have kept the suspension for two more hours: 31 minutes of
        // monotonic time lift it.
        let back = try await tripped()
        back.h.vault.clock.advance(-2 * hours)
        back.h.monotonic.advance(31 * minute)
        Self.expectRefusal(
            await back.h.fill(back.handle, in: back.fresh), .originMismatch, in: back.h, executorID: back.executorID,
            sessionID: back.fresh.sessionID)
        #expect(back.h.drafts(.breakerResumed).map(\.reason) == ["expired"])

        // The wall clock set forward two hours would have lifted it at once: five minutes of monotonic time do not.
        let forward = try await tripped()
        forward.h.vault.clock.advance(2 * hours)
        forward.h.monotonic.advance(5 * minute)
        Self.expectRefusal(
            await forward.h.fill(forward.handle, in: forward.fresh), .vaultSuspended, in: forward.h,
            sessionID: forward.fresh.sessionID)
        #expect(forward.h.drafts(.breakerResumed).isEmpty, "a wall clock set forward lifted the suspension")
        forward.h.monotonic.advance(25 * minute)
        Self.expectRefusal(
            await forward.h.fill(forward.handle, in: forward.fresh), .originMismatch, in: forward.h,
            executorID: forward.executorID, sessionID: forward.fresh.sessionID)
        #expect(forward.h.drafts(.breakerResumed).map(\.reason) == ["expired"])
    }
}

extension VaultFillAuditFields {
    /// The breaker key a breaker event's `fields` carry (`key:<name>`), for the tests.
    static func breakerKeyValue(_ fields: [String]?) -> String? {
        fields?.first { $0.hasPrefix(keyPrefix) }.map { String($0.dropFirst(keyPrefix.count)) }
    }
}
