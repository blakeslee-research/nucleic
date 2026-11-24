import AppIntents
#if NUCLEIC_APP
import HydrangeaProtocol
#endif

/// The interactive approve / deny an aggregate Live Activity (or widget) button fires — the flagship
/// "resolve from the lock screen without unlocking" path (docs/APP_INTENTS_OPPORTUNITIES §4.1).
///
/// It lives in the **Shared** group so both the app and the widget extension can reference it in
/// `Button(intent:)`. It carries plain `String` ids and compiles its real work only into the app,
/// gated on `#if NUCLEIC_APP` (a custom compilation condition set on the app target only). The
/// extension-side copy exists solely to satisfy the `Button(intent:)` type reference.
///
/// **The `LiveActivityIntent` conformance is load-bearing, not decorative.** iOS performs a plain
/// `AppIntent` fired from a widget / Live Activity button in the *widget extension's* process —
/// where `NUCLEIC_APP` is undefined, so `perform()` would compile down to the no-op `.result()`
/// below and the button would bounce, report success, and send nothing. `LiveActivityIntent` (like
/// `AudioPlaybackIntent`) is the marker that moves execution into the **app's** process, where
/// `RemoteStore` owns the live E2EE channel. Don't drop it back to `AppIntent`.
///
/// NB: the guard is `#if NUCLEIC_APP`, *not* `#if canImport(NucleicProtocol)`. `canImport` tests
/// module findability, not linkage — and because the app builds `NucleicProtocol` into the shared
/// DerivedData products dir, it's findable from the widget extension too. So `canImport` is `true`
/// in the extension, which would compile this branch there and fail on the app-only `RemoteStore`
/// / `IntentError` types. `NUCLEIC_APP` tracks target membership, which is what we actually mean.
///
/// Not discoverable in Shortcuts/Spotlight: it's button-only, driven by ids embedded at render time
/// (a human uses `AnswerApprovalIntent` for the spoken/Shortcuts path).
struct ApproveFromActivityIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Approve from Live Activity"
    static let isDiscoverable = false

    @Parameter(title: "Approval ID")
    var approvalID: String
    @Parameter(title: "Session ID")
    var sessionID: String
    @Parameter(title: "High Risk")
    var isHighRisk: Bool
    /// `true` = allow, `false` = deny.
    @Parameter(title: "Allow")
    var allow: Bool

    init() {}
    init(approvalID: String, sessionID: String, isHighRisk: Bool, allow: Bool) {
        self.approvalID = approvalID
        self.sessionID = sessionID
        self.isHighRisk = isHighRisk
        self.allow = allow
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        #if NUCLEIC_APP
        let store = RemoteStore.shared
        // §3.3 — a high-risk allow is never resolved inline; route to the app's biometric-gated card.
        // (Surfaces shouldn't render an inline Allow for high-risk in the first place; this is the
        // backstop so the intent can never be a softer path than the UI.)
        if isHighRisk, allow {
            try await handOff(to: store, reason: .needsAppConfirmation)
            return .result()
        }
        // Cloud lock-screen approvals are opt-in (SyncedSettings.resolveApprovalsViaCloud). When
        // off, don't push the decision over Nucleic's relay — hand off to the app to resolve it
        // locally (the foreground app can use the local network). Read the flag from the local
        // cache the sync layer keeps current, so a cold background launch decides without a host.
        guard SyncedSettings.resolveApprovalsViaCloud() else {
            try await handOff(to: store, reason: .resolveInApp)
            return .result()
        }
        // On: resolve inline over the Nucleic Edge. Dial relay-first with a longer budget — a
        // backgrounded/locked intent can't rely on LAN, and the relay handshake (mint token +
        // WebSocket upgrade + Noise) needs more time than a direct dial. `respondToApproval`
        // queues briefly on a dropped link (§3.1) and that counts as success; a lost
        // first-responder race is de-duped host-side (§3.4), so we never surface an error for it.
        _ = await store.awaitLiveConnection(timeout: 12, preferRelay: true)
        let decision: Decision = allow ? .allow(updatedInput: nil) : .deny(reason: nil)
        // Success when a Mac took the answer or it is held for the owning Mac to reconnect. An
        // answer that was not sent and is not held leaves the approval in the list, and the
        // button reports why (the plain-words reason) instead of looking like it worked.
        switch await store.respondToApproval(
            id: ApprovalID(rawValue: approvalID),
            sessionID: SessionID(rawValue: sessionID),
            decision: decision)
        {
        case .sent, .queued:
            return .result()
        case .notSent(let reason):
            throw IntentError.notSent(reason)
        }
        #else
        // Widget-extension build: never executed — the `LiveActivityIntent` conformance makes the
        // system perform this in the app process. If a button ever silently does nothing again,
        // suspect that conformance: this branch is what "nothing happened" looks like.
        return .result()
        #endif
    }
}

#if NUCLEIC_APP
/// The "resolve this in the app instead" half of the intent. Conformance is app-only because
/// `ForegroundContinuableIntent` is `@available(iOSApplicationExtension, unavailable)` — which is
/// fine, since `LiveActivityIntent` guarantees we only ever run in the app process.
extension ApproveFromActivityIntent: ForegroundContinuableIntent {
    /// Send the user to the app's approval card for this session, then *actually bring the app up*.
    ///
    /// `route(to:)` alone only sets `pendingRoute` on the store — in a backgrounded intent process
    /// there's no UI mounted to consume it, which is why the lock-screen button used to look dead
    /// on the relay-off path. `requestToContinueInForeground()` is what foregrounds this same
    /// process so the shell can pick the route up. It throws if the user declines the switch (or
    /// the surface can't offer one); in that case fall back to `reason`'s dialog, which tells them
    /// what to do by hand.
    @MainActor
    fileprivate func handOff(to store: RemoteStore, reason: IntentError) async throws {
        store.route(to: SessionID(rawValue: sessionID))
        do {
            try await requestToContinueInForeground()
        } catch {
            throw reason
        }
    }
}
#endif
