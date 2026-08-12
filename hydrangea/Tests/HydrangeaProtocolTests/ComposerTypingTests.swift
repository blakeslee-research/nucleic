import Foundation
import Testing

@testable import HydrangeaProtocol

/// Wire + ledger behavior for the mesh's shared composer draft (the "composer.typing" state
/// channel): the `ComposerTypingState` payload, the `ClientMsg.composerTyping` relay verb, the
/// `canStreamComposer` capability gate, and the lock → settle → clear lifecycle through
/// `CastLedger`.
@Suite struct ComposerTypingTests {
    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try CBORDecoder().decode(T.self, from: CBOREncoder().encode(value))
    }

    private let origin = String(repeating: "ab", count: 32)
    private let sessionID = SessionID(rawValue: "s1")

    @Test func payloadRoundTripsAndTruncates() throws {
        let state = ComposerTypingState(
            sessionID: sessionID, deviceID: origin, deviceName: "Blake's iPhone",
            text: "let me also add a test for", at: Date(timeIntervalSince1970: 1_700_000_000))
        #expect(try roundTrip(state) == state)
        #expect(try roundTrip(state.settled()) == state.settled())

        // The streamed draft is a preview, not a transfer: init truncates past the cap.
        let long = ComposerTypingState(
            sessionID: sessionID, deviceID: origin, deviceName: "Studio",
            text: String(repeating: "x", count: ComposerTypingState.maxTextChars + 500),
            at: Date(timeIntervalSince1970: 0))
        #expect(long.text.count == ComposerTypingState.maxTextChars)
    }

    @Test func payloadDecodesThroughCastEnvelope() throws {
        let state = ComposerTypingState(
            sessionID: sessionID, deviceID: origin, deviceName: "Studio",
            text: "draft", at: Date(timeIntervalSince1970: 1_700_000_000))
        let cast = WireCast(
            originHostID: origin, channel: MeshCastChannel.composerTyping, castSeq: 1,
            mode: .state, key: sessionID.rawValue, typeID: ComposerTypingState.typeID,
            payload: try #require(state.encodedCastPayload()), sentAt: state.at)
        #expect(ComposerTypingState.decode(cast) == state)
        // A different typeID is simply not this feature's cast.
        let foreign = WireCast(
            originHostID: origin, channel: MeshCastChannel.composerTyping, castSeq: 2,
            mode: .state, key: sessionID.rawValue, typeID: "nucleic.other.v1",
            payload: try #require(state.encodedCastPayload()), sentAt: state.at)
        #expect(ComposerTypingState.decode(foreign) == nil)
    }

    @Test func freshnessGuardsTheLock() {
        let published = Date(timeIntervalSince1970: 1_700_000_000)
        let state = ComposerTypingState(
            sessionID: sessionID, deviceID: origin, deviceName: "Studio",
            text: "draft", at: published)
        #expect(state.isFresh(at: published))
        #expect(state.locksComposers(at: published))
        #expect(state.isFresh(at: published.addingTimeInterval(ComposerTypingState.staleTimeout - 1)))
        // At (or past) the stale deadline the entry no longer locks — the crash guard for an
        // editor that vanished without settling.
        #expect(!state.isFresh(at: published.addingTimeInterval(ComposerTypingState.staleTimeout)))
        #expect(!state.locksComposers(at: published.addingTimeInterval(ComposerTypingState.staleTimeout)))
    }

    /// Settling drops the editing claim and nothing else: the text is what every composer picks
    /// up, and a settled entry locks nobody however recent it is.
    @Test func settlingKeepsTheTextAndLocksNobody() {
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        let editing = ComposerTypingState(
            sessionID: sessionID, deviceID: origin, deviceName: "Studio",
            text: "let me also add", at: at)
        #expect(editing.editing)
        let settled = editing.settled()
        #expect(settled.text == editing.text)
        #expect(settled.deviceID == editing.deviceID)
        #expect(!settled.editing)
        #expect(!settled.locksComposers(at: at))
        // Freshness is only about the lock, so a settled entry stays usable indefinitely — a
        // device that opens the chat an hour later still picks the draft up.
        #expect(!settled.locksComposers(at: at.addingTimeInterval(3600)))
        #expect(settled.settled() == settled)
    }

    @Test func composerTypingClientMsgRoundTrips() throws {
        let typing = WireComposerTyping(sessionID: sessionID, text: "half a thou", active: true)
        if case .composerTyping(let decoded) = try roundTrip(ClientMsg.composerTyping(typing)) {
            #expect(decoded == typing)
        } else {
            Issue.record("composerTyping did not round-trip")
        }

        // Both stop reports round-trip: the settle carries the final text (every composer keeps
        // it), the clear carries none (the draft was consumed — empty them all).
        for stop in [
            WireComposerTyping(sessionID: sessionID, text: "half a thou", active: false),
            WireComposerTyping(sessionID: sessionID, text: "", active: false),
        ] {
            if case .composerTyping(let decoded) = try roundTrip(ClientMsg.composerTyping(stop)) {
                #expect(decoded == stop)
            } else {
                Issue.record("composerTyping stop did not round-trip")
            }
        }
    }

    @Test func legacyTolerance() throws {
        // A host that predates composer streaming never advertises it.
        let legacyCaps = try JSONDecoder().decode(WireCapabilities.self, from: Data("""
            {"canModifyToolInput": true, "allowAlwaysScopes": []}
            """.utf8))
        #expect(legacyCaps.canStreamComposer == false)

        // A minimal report decodes with safe defaults (no text, not active).
        let bare = try JSONDecoder().decode(WireComposerTyping.self, from: Data("""
            {"sessionID": "s1"}
            """.utf8))
        #expect(bare.text.isEmpty)
        #expect(bare.active == false)

        // A peer that predates settling only ever published entries while typing, so an entry
        // without the flag is an editing one — it must still lock, not silently settle.
        let legacyPayload = ComposerTypingStateLegacy(
            sessionID: sessionID, deviceID: origin, deviceName: "Studio", text: "hi",
            at: Date(timeIntervalSince1970: 1_700_000_000)
        ).encodedCastPayload()
        let legacyState = try CBORDecoder().decode(
            ComposerTypingState.self, from: try #require(legacyPayload))
        #expect(legacyState.editing)
        #expect(legacyState.text == "hi")
    }

    @Test func channelPolicyIsStateScopedPerSession() {
        let policy = CastChannelRegistry.policy(for: MeshCastChannel.composerTyping)
        #expect(policy.mode == .state)
        // The cap comfortably fits a max-length draft plus the envelope, but stays a signal.
        #expect(policy.maxPayloadBytes <= 64 * 1024)
    }

    /// The lock → settle → clear lifecycle through the client-side ledger: successive drafts
    /// compact to the latest per session; the settle keeps that text as the session's shared
    /// draft while releasing the lock; only the tombstone (sent / emptied) drops the key.
    @Test func ledgerLocksThenSettlesThenClears() throws {
        func typingCast(
            _ seq: UInt64, text: String, editing: Bool = true, deleted: Bool = false
        ) throws -> WireCast {
            let state = ComposerTypingState(
                sessionID: sessionID, deviceID: origin, deviceName: "Studio",
                text: text, at: Date(timeIntervalSince1970: Double(seq)), editing: editing)
            let payload = state.encodedCastPayload()
            return WireCast(
                originHostID: origin, channel: MeshCastChannel.composerTyping, castSeq: seq,
                mode: .state, key: sessionID.rawValue, typeID: ComposerTypingState.typeID,
                payload: try #require(payload), deleted: deleted, sentAt: state.at)
        }
        func held(_ ledger: CastLedger) throws -> ComposerTypingState {
            let cast = ledger.stateValues(channel: MeshCastChannel.composerTyping)[sessionID.rawValue]
            let decoded = cast.flatMap { ComposerTypingState.decode($0) }
            return try #require(decoded)
        }

        var ledger = CastLedger()
        ledger.apply([try typingCast(1, text: "hel"), try typingCast(2, text: "hello wor")])
        #expect(ledger.stateValues(channel: MeshCastChannel.composerTyping).count == 1)
        let latest = try held(ledger)
        #expect(latest.text == "hello wor")
        #expect(latest.editing)

        // Going idle settles the entry rather than dropping it: the key survives holding the
        // same text, which is what every composer picks up — but it locks nobody.
        ledger.apply([try typingCast(3, text: "hello world", editing: false)])
        let settled = try held(ledger)
        #expect(settled.text == "hello world")
        #expect(!settled.locksComposers(at: settled.at))

        // The tombstone (the draft was sent, or emptied) compacts the key away and is itself
        // filtered from state values.
        ledger.apply([try typingCast(4, text: "", editing: false, deleted: true)])
        #expect(ledger.stateValues(channel: MeshCastChannel.composerTyping).isEmpty)
    }
}

/// `ComposerTypingState` as a peer that predates settling encodes it — same `typeID`, no
/// `editing` key — so `legacyTolerance` can check what this build makes of one.
private struct ComposerTypingStateLegacy: CastPayload {
    static let typeID = ComposerTypingState.typeID
    let sessionID: SessionID
    let deviceID: String
    let deviceName: String
    let text: String
    let at: Date
}
