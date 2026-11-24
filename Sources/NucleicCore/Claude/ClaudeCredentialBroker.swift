import Foundation
import HydrangeaPluginClaude
import HydrangeaCore
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// os.Logger on Darwin; the stderr shim in LinuxSupport.swift elsewhere.
#if canImport(os)
import os
#endif

/// Claude subscription auth tracing (category "claudeauth"), shared by ``ClaudeCredentialBroker``,
/// the token proxy and, through ``NucleicLogSink/claudeAuth``, the plugin's ``ClaudeOAuth``. The
/// refresh path is otherwise silent, so a stale/revoked refresh token or a transient endpoint
/// failure is invisible in production — exactly the "refresh isn't working" case. Everything logged
/// here is token-free (statuses and OAuth error codes only).
let claudeAuthLog = Logger(subsystem: "com.nucleic", category: "claudeauth")

/// Mediates Claude subscription authentication for every Nucleic session — Nucleic drives the OAuth
/// flow itself, so no external terminal or `claude` CLI login is ever required.
///
/// **Sign-in.** ``loginInteractively()`` runs the Authorization-Code-with-PKCE flow through
/// ``ClaudeOAuth``: it opens Anthropic's consent page in the browser, catches the redirect on a
/// localhost loopback (falling back to a pasted code), exchanges it for the access/refresh pair, and
/// writes the credential straight into ``ClaudeLoginKeychain`` — the same store the credential mesh
/// seals to runners and paired devices over Hydrangea. The moment a user signs in through Nucleic,
/// every device sharing that mesh can use the login.
///
/// **Per-turn preparation.** Containerized Claude processes cannot read the Keychain, so before a
/// turn this broker checks the canonical credential's expiry and, near expiry, refreshes it *itself*
/// against the token endpoint (again via ``ClaudeOAuth``). The rotating refresh token never leaves
/// the broker, and no login file is ever written into a session home or read back from one: the
/// broker hands the turn only the short-lived access token. Where the host runs the container token
/// proxy, the plugin's `ClaudeModelProxy` swaps that token for a public stand-in before the
/// container's Claude starts, and the proxy attaches the real token to each request.
///
/// Calls are actor-isolated and further serialized by an explicit FIFO gate, so two sessions can
/// never exchange the same rotating refresh token concurrently.
public actor ClaudeCredentialBroker {
    public enum Preparation: Sendable, Equatable {
        case ready(accessToken: String?)
        case refreshed(accessToken: String)
        case loginRequired(String)
        case unavailable(String)
    }

    public enum LoginResult: Sendable, Equatable {
        case connected
        case failed(String)
    }

    typealias RefreshMaterial = ClaudeCredentialFile.RefreshMaterial

    /// Where the broker reads and writes the canonical login. Production is Nucleic's own
    /// ``ClaudeLoginKeychain`` item; tests inject an in-memory pair so no real credential is touched.
    public struct LoginStore: Sendable {
        public var read: @Sendable () -> String?
        public var write: @Sendable (String) -> Bool

        public init(
            read: @escaping @Sendable () -> String?, write: @escaping @Sendable (String) -> Bool
        ) {
            self.read = read
            self.write = write
        }

        public static let keychain = LoginStore(
            read: { ClaudeLoginKeychain.read() }, write: { ClaudeLoginKeychain.write($0) })
    }

    /// The refresh token of one credential generation was rejected (`invalid_grant`): every refresh
    /// of that generation is stopped until the store yields a different one (a mirrored seal from
    /// the refresher, or a sign-in). Mirrors the daemon's recorded `needsLogin` status.
    public struct NeedsLogin: Sendable, Equatable {
        /// The rejected generation (a token-free fingerprint, see ``generation(of:)``).
        public let generation: String
        public let since: Date
        public let detail: String
    }

    /// Opens a URL in the user's browser. Injected by the app (`NSWorkspace`); defaults to `open(1)`
    /// so the broker works headlessly and in tests.
    public typealias URLOpener = @Sendable (URL) -> Void
    /// Presents the copy-paste fallback: given the consent URL, returns the code the user pasted (or
    /// nil if they cancelled). Injected by the app; nil disables the fallback (loopback-only).
    public typealias CodePrompt = @Sendable (URL) async -> String?
    /// Whether THIS device may advance the rotating refresh token right now. The mesh elects a
    /// single refresher per credential (``CredentialRefreshLease``); when another member holds the
    /// lease, the local broker must not rotate too — two concurrent refreshers revoke each other's
    /// token, which is exactly how a still-connected runner can strand this device's login. Returns
    /// true when this device is the elected holder (or no live lease exists). `nil` ⇒ always permit
    /// (single-device setups, tests) — the previous unconditional behavior.
    public typealias RefreshPolicy = @Sendable () async -> Bool

    private let oauth: ClaudeOAuth
    private let processHost: ProcessHost
    private let openURL: URLOpener?
    private let promptForCode: CodePrompt?
    private let now: @Sendable () -> Date
    private let refreshLeeway: TimeInterval
    private let loginTimeoutNanos: UInt64
    private var localRefreshPermitted: RefreshPolicy?
    private let store: LoginStore
    /// Set when the refresh token of `generation` was rejected; see ``NeedsLogin``.
    private var rejected: NeedsLogin? {
        didSet { if oldValue != rejected { loginNeedObserver?() } }
    }
    /// Why the last turn preparation could not hand out a login (see ``noteLoginState(_:)``), bound
    /// to the credential generation it was made for. Kept until a later preparation is ready, a
    /// sign-in succeeds, a refresh succeeds, or the store yields a different generation.
    private var reportedLoginRequired: LoginReport? {
        didSet { if oldValue != reportedLoginRequired { loginNeedObserver?() } }
    }

    /// A login-required report and the generation of the stored credential when it was made; nil
    /// when there was no credential with refresh metadata to name (a missing or malformed login).
    private struct LoginReport: Equatable {
        let message: String
        let generation: String?
    }
    private var loginNeedObserver: (@Sendable () -> Void)?
    /// How many times a latch has been announced in the log (once per rejected generation).
    private(set) var latchLogCount = 0
    /// Reserved for future container-side operations; the OAuth flow no longer needs it, but the
    /// app still constructs the broker with it and tests may exercise container paths.
    private let containerManager: ContainerManager?
    /// Swift actors are reentrant across awaits, so actor isolation alone does not serialize a
    /// networked refresh. This explicit FIFO gate keeps one credential lineage in flight at a time.
    private var operationInProgress = false
    private var operationWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        containerManager: ContainerManager?,
        oauth: ClaudeOAuth = ClaudeOAuth(log: NucleicLogSink.claudeAuth),
        processHost: ProcessHost = ProcessHost(),
        openURL: URLOpener? = nil,
        promptForCode: CodePrompt? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        refreshLeeway: TimeInterval = 30 * 60,
        loginTimeoutNanos: UInt64 = 10 * 60 * 1_000_000_000,
        localRefreshPermitted: RefreshPolicy? = nil,
        loginStore: LoginStore = .keychain
    ) {
        self.containerManager = containerManager
        self.oauth = oauth
        self.processHost = processHost
        self.openURL = openURL
        self.promptForCode = promptForCode
        self.now = now
        self.refreshLeeway = refreshLeeway
        self.loginTimeoutNanos = loginTimeoutNanos
        self.localRefreshPermitted = localRefreshPermitted
        self.store = loginStore
    }

    /// Install the mesh refresh policy after construction. The app builds the broker before the
    /// store that elects the refresher exists, so the store installs it once it starts syncing.
    public func setLocalRefreshPolicy(_ policy: RefreshPolicy?) {
        localRefreshPermitted = policy
    }

    // MARK: - Per-turn preparation

    /// Prepare one container home for a Claude turn. Calls are actor-serialized, so two sessions
    /// can never exchange the same rotating refresh token concurrently.
    public func prepare(container spec: ContainerSpec) async -> Preparation {
        await prepareEvaluated(container: spec).preparation
    }

    /// A preparation together with the credential generation it was evaluated against, so the
    /// port can report a `.loginRequired` outcome back through
    /// ``noteLoginState(_:evaluatedGeneration:)`` without a replacement that landed meanwhile
    /// inheriting the old failure.
    public struct EvaluatedPreparation: Sendable, Equatable {
        public let preparation: Preparation
        public let generation: EvaluatedGeneration
    }

    /// The generation a preparation evaluated; `value` is nil when the store held no credential
    /// with refresh metadata to name.
    public struct EvaluatedGeneration: Sendable, Equatable {
        public let value: String?
        public init(_ value: String?) { self.value = value }
    }

    /// ``prepare(container:)`` plus the generation the outcome was decided for.
    public func prepareEvaluated(container spec: ContainerSpec) async -> EvaluatedPreparation {
        var generation = EvaluatedGeneration(nil)
        let preparation = await prepareBody(container: spec, evaluated: &generation)
        return EvaluatedPreparation(preparation: preparation, generation: generation)
    }

    private func prepareBody(
        container spec: ContainerSpec, evaluated: inout EvaluatedGeneration
    ) async -> Preparation {
        await acquireOperation()
        defer { releaseOperation() }

        guard let home = spec.env["CLAUDE_CONFIG_DIR"], !home.isEmpty else {
            return .unavailable("Claude container has no credential directory")
        }
        // A configured API key outranks subscription OAuth and needs no broker.
        // No login is written into the home: the broker reads the canonical login from its store
        // only, and sessions receive only the access token carried by `Preparation`. Nothing here
        // touches the home. A `.credentials.json` an older build or the container left there is
        // removed unread by the session-home scrub (rule EH1, unconditional) right after the
        // directory check at turn setup; a removal here would run after awaits that can last
        // minutes, by path, in a directory a sibling session may have swapped for a link.
        if let key = spec.env["ANTHROPIC_API_KEY"],
           !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .ready(accessToken: nil)
        }

        guard let credential = store.read(),
              ClaudeLoginKeychain.isValidLogin(credential),
              let currentAccessToken = ClaudeLoginKeychain.accessToken(credential)
        else {
            return .loginRequired("No Claude subscription login is available")
        }
        guard let material = Self.refreshMaterial(from: credential) else {
            return .loginRequired("Claude login is missing refresh metadata")
        }
        let generation = Self.generation(of: material.refreshToken)
        evaluated = EvaluatedGeneration(generation)
        releaseSupersededRejection(current: generation)
        releaseSupersededReport(current: generation)

        guard Self.needsRefresh(
            expiresAt: material.expiresAt, now: now(), leeway: refreshLeeway
        ) else {
            return .ready(accessToken: currentAccessToken)
        }

        // This generation's refresh token was already rejected: there is nothing to try until a
        // newer credential lands, so serve the unexpired token or report that sign-in is needed.
        if rejected?.generation == generation {
            return recoverAfterFailedRefresh(evaluated: &evaluated)
        }

        // Near expiry, but another mesh member holds the refresh lease: don't rotate here (a second
        // refresher would revoke the holder's token). Use the current token while it is still valid
        // and let the holder's mirror-back converge us; only sign-in when nothing usable remains.
        if await localRefreshPermitted?() == false {
            claudeAuthLog.notice("Claude refresh deferred to the mesh lease holder; using current token")
            return recoverAfterFailedRefresh(evaluated: &evaluated)
        }

        // Near expiry: rotate the token ourselves against Anthropic's endpoint. No container, no
        // CLI — the same code path a runner or paired device can use to keep the mesh fresh.
        switch await refreshShielded(refreshToken: material.refreshToken) {
        case .refreshed(let refreshedJSON) where ClaudeLoginKeychain.isValidLogin(refreshedJSON):
            persistRefreshed(refreshedJSON)
            rejected = nil
            reportedLoginRequired = nil
            // One snapshot decides both the outcome and the generation it is reported against, so
            // a replacement landing between two reads cannot split them.
            let refreshedCredential = store.read()
            evaluated = EvaluatedGeneration(
                refreshedCredential.flatMap { Self.refreshMaterial(from: $0) }
                    .map { Self.generation(of: $0.refreshToken) })
            guard let refreshed = refreshedCredential,
                  let refreshedAccessToken = ClaudeLoginKeychain.accessToken(refreshed),
                  let refreshedExpiry = ClaudeLoginKeychain.expiresAt(refreshed),
                  !Self.needsRefresh(expiresAt: refreshedExpiry, now: now(), leeway: refreshLeeway)
            else {
                return .loginRequired("Claude did not return a usable refreshed login")
            }
            return .refreshed(accessToken: refreshedAccessToken)
        case .refreshed:
            // A 2xx that isn't a usable login (should not happen) — treat as transient.
            return recoverAfterFailedRefresh(evaluated: &evaluated)
        case .invalidGrant:
            // The refresh token was rejected — almost always because another mesh member already
            // rotated it and the newer credential hasn't been mirrored back yet. Latch the rejected
            // generation so it is not retried, then recover from the store rather than blocking a
            // turn that still has a usable access token.
            latchRejection(generation: generation)
            return recoverAfterFailedRefresh(evaluated: &evaluated)
        case .transientFailure:
            claudeAuthLog.notice("Claude refresh failed transiently preparing a turn — using current token if valid")
            return recoverAfterFailedRefresh(evaluated: &evaluated)
        }
    }

    /// Recover after a refresh that did not rotate the token. A mirror-back from another mesh
    /// member lands straight in the store, so re-read for it first; then hand back the current
    /// access token only while it has not actually expired — never a definitively-dead token — and
    /// require sign-in only when nothing usable remains.
    ///
    /// That re-read is the snapshot that decides the outcome, so it also names the generation the
    /// outcome is reported against (stamped into `evaluated`): a mirror landing across the refresh
    /// await is reported for the generation that landed, not the one the refresh started from.
    private func recoverAfterFailedRefresh(
        evaluated: inout EvaluatedGeneration
    ) -> Preparation {
        let recovered = store.read()
        evaluated = EvaluatedGeneration(
            recovered.flatMap { Self.refreshMaterial(from: $0) }
                .map { Self.generation(of: $0.refreshToken) })
        guard let credential = recovered,
              ClaudeLoginKeychain.isValidLogin(credential),
              let accessToken = ClaudeLoginKeychain.accessToken(credential),
              let expiresAt = ClaudeLoginKeychain.expiresAt(credential),
              expiresAt > now().timeIntervalSince1970 * 1_000
        else {
            return .loginRequired(
                rejected == nil
                    ? "Claude could not refresh the login — sign in again"
                    : "Claude rejected the stored login's refresh token — sign in again")
        }
        return .ready(accessToken: accessToken)
    }

    /// The current subscription access token, refreshed through Nucleic's own OAuth when near
    /// expiry — so *out-of-turn* consumers (subscription-usage polling, provider availability) get a
    /// live token without depending on a session turn or the external `claude` CLI to rotate it.
    /// Returns nil when there is no subscription login (API-key mode or signed out). Serialized with
    /// `prepare`/`loginInteractively` via the same gate, so it never forks the refresh lineage.
    public func freshAccessToken() async -> String? {
        // Fast path (companion item E1): a stored, valid login that is outside the refresh window
        // needs no network call and cannot race a rotation, so it is returned without entering the
        // FIFO gate. A sign-in (which holds the gate for as long as the browser round-trip takes)
        // or another session's refresh then never blocks a request that has a good token. The gated
        // path's only other work on every call is the two supersession releases below; they are
        // plain actor state (no await), so they run here too, against the same store read.
        // Everything else (near expiry, a latched or deferred refresh, no usable login) goes
        // through the gate exactly as before.
        if let credential = store.read(),
           ClaudeLoginKeychain.isValidLogin(credential),
           let material = Self.refreshMaterial(from: credential),
           !Self.needsRefresh(expiresAt: material.expiresAt, now: now(), leeway: refreshLeeway),
           let accessToken = ClaudeLoginKeychain.accessToken(credential)
        {
            let generation = Self.generation(of: material.refreshToken)
            releaseSupersededRejection(current: generation)
            releaseSupersededReport(current: generation)
            return accessToken
        }

        await acquireOperation()
        defer { releaseOperation() }

        guard let credential = store.read(),
              ClaudeLoginKeychain.isValidLogin(credential),
              let material = Self.refreshMaterial(from: credential)
        else { return nil }
        let generation = Self.generation(of: material.refreshToken)
        releaseSupersededRejection(current: generation)
        releaseSupersededReport(current: generation)

        guard Self.needsRefresh(expiresAt: material.expiresAt, now: now(), leeway: refreshLeeway)
        else { return ClaudeLoginKeychain.accessToken(credential) }

        // This generation's refresh token was rejected: make no network call and log nothing. The
        // unexpired access token still serves; once it expires the caller gets nil (sign in).
        if rejected?.generation == generation { return currentAccessTokenIfUnexpired() }

        // Another mesh member holds the refresh lease: defer to it rather than racing a rotation.
        if await localRefreshPermitted?() == false {
            return currentAccessTokenIfUnexpired()
        }

        // Near expiry: rotate ourselves.
        switch await refreshShielded(refreshToken: material.refreshToken) {
        case .refreshed(let refreshedJSON) where ClaudeLoginKeychain.isValidLogin(refreshedJSON):
            persistRefreshed(refreshedJSON)
            rejected = nil
            reportedLoginRequired = nil
            let current = store.read() ?? refreshedJSON
            return ClaudeLoginKeychain.accessToken(current)
        case .refreshed, .transientFailure:
            // Transient — the current token may still authenticate; hand it back only if it hasn't
            // actually expired, so a caller never fetches with a definitively-dead token.
            return currentAccessTokenIfUnexpired()
        case .invalidGrant:
            // The lineage is dead. Latch it so the next sweep does not repeat the request. A
            // mirror-back may have landed a newer token; prefer it, else the current one while
            // valid, else nil so the caller surfaces a clean re-login.
            latchRejection(generation: generation)
            return currentAccessTokenIfUnexpired()
        }
    }

    /// The network refresh, shielded from the calling task's cancellation (companion item E1): a
    /// caller that is cancelled mid-flight (a request's deadline, a turn's stop) must not abandon a
    /// refresh the token endpoint may already have rotated, because the rotated refresh token would
    /// then be lost and the next refresh of the old one answers `invalid_grant` on every device.
    /// The request runs in a task the caller's cancellation does not reach, its value is awaited,
    /// and the caller (which does not throw) goes on to store the result. `ClaudeOAuth.liveTransport`
    /// does not observe cancellation itself (a `dataTask` inside a plain continuation, no
    /// `onCancel`), so on the live path this changes nothing; an injected transport that does
    /// observe it is what the shield protects.
    private func refreshShielded(refreshToken: String) async -> ClaudeOAuth.RefreshOutcome {
        let oauth = self.oauth
        return await Task.detached { await oauth.refresh(refreshToken: refreshToken) }.value
    }

    /// The current access token, but only while it has not actually expired — the store is re-read
    /// so a token another mesh member just mirrored back is preferred. Returns nil when nothing
    /// usable remains, so a caller cleanly surfaces re-login instead of fetching with a dead token.
    private func currentAccessTokenIfUnexpired() -> String? {
        guard let credential = store.read(),
              ClaudeLoginKeychain.isValidLogin(credential),
              let expiresAt = ClaudeLoginKeychain.expiresAt(credential),
              expiresAt > now().timeIntervalSince1970 * 1_000
        else { return nil }
        return ClaudeLoginKeychain.accessToken(credential)
    }

    /// Persist a freshly-minted credential, newest-wins, so a token another session or a paired
    /// device landed in the meantime is never downgraded (mirrors `CredentialProvider.landUpdate`).
    private func persistRefreshed(_ json: String) {
        guard ClaudeLoginKeychain.shouldWriteBack(candidate: json, current: store.read())
        else { return }
        _ = store.write(json)
    }

    // MARK: - Rejected refresh token (invalid_grant)

    /// A token-free fingerprint naming one credential generation: the first 12 hex digits of the
    /// refresh token's SHA-256. A rotation, a mirrored seal or a sign-in changes the refresh token,
    /// so a different fingerprint means a different generation; the token itself is never logged.
    static func generation(of refreshToken: String) -> String {
        SHA256.hash(data: Data(refreshToken.utf8)).prefix(6)
            .map { String(format: "%02x", $0) }.joined()
    }

    /// The needs-login status while the stored credential's refresh token is the rejected one, else
    /// nil. A newer credential in the store releases the latch first.
    public func needsLoginStatus() -> NeedsLogin? {
        refreshLatchActive() ? rejected : nil
    }

    /// Install the store's nudge for "the login-needed answer may have changed" (a latch set or
    /// released, a turn preparation reporting sign-in, a sign-in). The nudge carries nothing: the
    /// observer re-asks ``loginNeededMessage()``, so a late or reordered delivery cannot publish a
    /// stale answer. Replaces any earlier observer; `nil` removes it.
    public func setLoginNeedObserver(_ observer: (@Sendable () -> Void)?) {
        loginNeedObserver = observer
    }

    /// The latch while it is also the reason a login is unusable: the rejected generation is still
    /// the stored one and its access token has expired too. Until then the unexpired access token
    /// still serves and the mesh may yet mirror a newer credential in, so nobody is asked to sign in.
    public func loginRequiredStatus() -> NeedsLogin? {
        guard let latched = needsLoginStatus() else { return nil }
        return currentAccessTokenIfUnexpired() == nil ? latched : nil
    }

    /// The message to show while Claude needs a sign-in, else nil: a latched-and-expired credential
    /// (with the latch detail) or what the last turn preparation reported.
    public func loginNeededMessage() -> String? {
        if let latched = latchedLoginMessage() { return latched }
        // A report made for an older generation is dropped once the store yields a different one.
        if reportedLoginRequired != nil, let current = currentGeneration() {
            releaseSupersededReport(current: current)
        }
        return reportedLoginRequired?.message
    }

    /// The sign-in message while the latch is the reason the stored login is unusable (the rejected
    /// generation is still stored and its access token has expired too), else nil. Unlike
    /// ``loginNeededMessage()`` it ignores what a turn preparation reported, so a caller can tell
    /// the latch is the known cause (host placement, where the CLI may otherwise use its own login).
    public func latchedLoginMessage() -> String? {
        guard let latched = loginRequiredStatus() else { return nil }
        return "Claude login expired: \(latched.detail) — sign in again"
    }

    /// ``latchedLoginMessage()`` together with the generation it was decided for, read from ONE
    /// store snapshot. Host placement reports it with ``noteLoginState(_:evaluatedGeneration:)``,
    /// so a replacement that lands between asking and reporting is not stamped with the old failure.
    public struct EvaluatedLoginMessage: Sendable, Equatable {
        public let message: String
        public let generation: EvaluatedGeneration
        public init(message: String, generation: EvaluatedGeneration) {
            self.message = message
            self.generation = generation
        }
    }

    public func latchedLoginMessageEvaluated() -> EvaluatedLoginMessage? {
        guard rejected != nil else { return nil }
        let credential = store.read()
        let material = credential.flatMap { Self.refreshMaterial(from: $0) }
        let generation = material.map { Self.generation(of: $0.refreshToken) }
        if let generation { releaseSupersededRejection(current: generation) }
        guard let latched = rejected else { return nil }
        // The access token still serves while it has not expired: nobody is asked to sign in.
        if let credential, ClaudeLoginKeychain.isValidLogin(credential),
           let expiresAt = ClaudeLoginKeychain.expiresAt(credential),
           expiresAt > now().timeIntervalSince1970 * 1_000 {
            return nil
        }
        return EvaluatedLoginMessage(
            message: "Claude login expired: \(latched.detail) — sign in again",
            generation: EvaluatedGeneration(generation))
    }

    /// A turn preparation's outcome as the credential port saw it: the `.loginRequired` message, or
    /// nil once a later preparation handed out a login. Lets a session start say why it has no
    /// Claude credential instead of only receiving an empty environment.
    ///
    /// A preparation's report passes the generation it evaluated: a report whose generation is no
    /// longer the stored one is dropped, because the credential it described was replaced (and
    /// possibly already cleared) before the port got to report. Without one, the report is bound
    /// to the stored generation now.
    ///
    /// A clear (`message == nil`) is generation-checked the same way: a `.ready`/`.refreshed` for
    /// generation G clears only a report stamped G, so a late success for an older generation
    /// cannot erase a newer failure. A clear that evaluated no generation (an API key outranking
    /// the login) names no credential and clears any report, as does one passed without a
    /// generation.
    public func noteLoginState(_ message: String?, evaluatedGeneration: EvaluatedGeneration? = nil) {
        guard let message else {
            if let evaluated = evaluatedGeneration?.value,
               let reported = reportedLoginRequired, reported.generation != evaluated {
                return
            }
            reportedLoginRequired = nil
            return
        }
        if let evaluatedGeneration {
            guard evaluatedGeneration.value == currentGeneration() else { return }
            reportedLoginRequired = LoginReport(message: message, generation: evaluatedGeneration.value)
        } else {
            reportedLoginRequired = LoginReport(message: message, generation: currentGeneration())
        }
    }

    /// The generation of the credential in the store now; nil when there is none with refresh
    /// metadata.
    private func currentGeneration() -> String? {
        guard let credential = store.read(),
              let material = Self.refreshMaterial(from: credential)
        else { return nil }
        return Self.generation(of: material.refreshToken)
    }

    /// The generation (``generation(of:)``) of the stored subscription login, read as it stands:
    /// no refresh, no network call, no wait on the operation gate, and no latch released. nil when
    /// there is no valid login with refresh metadata. A different value means the credential was
    /// replaced — rotated, mirrored in from another member, or signed in again — which is all a
    /// caller holding off a rejected credential needs to know.
    public func storedCredentialGeneration() -> String? {
        guard let credential = store.read(),
              ClaudeLoginKeychain.isValidLogin(credential),
              let material = Self.refreshMaterial(from: credential)
        else { return nil }
        return Self.generation(of: material.refreshToken)
    }

    /// Drop a login-required report made for a different generation than the stored one: the
    /// credential it described has been replaced, so its "sign in" no longer applies. A report that
    /// named no generation is superseded by any credential that has one.
    private func releaseSupersededReport(current generation: String) {
        guard let reported = reportedLoginRequired, reported.generation != generation else { return }
        reportedLoginRequired = nil
    }

    /// Whether refreshing is currently stopped for the stored credential's generation. Re-reads the
    /// store, so a credential mirrored in from the refresher clears the latch here; the provider
    /// credential sweep asks this before calling ``freshAccessToken()``.
    public func refreshLatchActive() -> Bool {
        guard rejected != nil else { return false }
        guard let credential = store.read(),
              let material = Self.refreshMaterial(from: credential)
        else { return true }
        releaseSupersededRejection(current: Self.generation(of: material.refreshToken))
        return rejected != nil
    }

    /// Record that the refresh token of `generation` was rejected and say so once. Later attempts
    /// at the same generation are silent (see the latch checks in ``freshAccessToken()`` and
    /// ``prepare(container:)``).
    private func latchRejection(generation: String) {
        guard rejected?.generation != generation else { return }
        rejected = NeedsLogin(
            generation: generation, since: now(),
            detail: "the Claude token endpoint rejected the refresh token (invalid_grant)")
        latchLogCount += 1
        claudeAuthLog.error(
            "Claude refresh latched: invalid_grant for credential generation \(generation, privacy: .public); waiting for a newer credential or login")
    }

    /// Drop the latch once the store holds a different generation than the rejected one.
    private func releaseSupersededRejection(current generation: String) {
        guard let rejected, rejected.generation != generation else { return }
        self.rejected = nil
        claudeAuthLog.notice(
            "Claude refresh latch released: newer credential generation \(generation, privacy: .public)")
    }

    // MARK: - Interactive sign-in

    /// Run the Claude subscription sign-in end to end inside Nucleic. Opens Anthropic's browser
    /// consent page, captures the redirect (loopback preferred, pasted code as fallback), exchanges
    /// the authorization code for the credential, and stores it. The browser stays Anthropic-owned;
    /// everything else — PKCE, the redirect capture, the token exchange, persistence — is Nucleic's.
    public func loginInteractively() async -> LoginResult {
        await acquireOperation()
        defer { releaseOperation() }

        let pkce = ClaudeOAuth.PKCE.generate()
        let timeout = Double(loginTimeoutNanos) / 1_000_000_000

        #if canImport(Network)
        if let loopback = OAuthLoopback.start() {
            defer { loopback.stop() }
            let url = ClaudeOAuth.authorizeURL(redirectURI: loopback.redirectURI, pkce: pkce)
            await open(url)
            do {
                let callback = try await loopback.waitForCallback(timeout: timeout)
                guard callback.state == pkce.state else {
                    return .failed("Claude sign-in response did not match this request")
                }
                return await finishLogin(
                    rawCode: callback.code, pkce: pkce, redirectURI: loopback.redirectURI)
            } catch {
                // Loopback timed out or was cancelled — fall through to the paste fallback below so
                // a blocked local port never strands the user.
            }
        }
        #endif

        // Fallback: consent page renders the code for the user to paste back into Nucleic.
        guard let promptForCode else {
            return .failed(
                "Nucleic could not open a local sign-in listener. Try again, or configure an "
                + "ANTHROPIC_API_KEY.")
        }
        let url = ClaudeOAuth.authorizeURL(redirectURI: ClaudeOAuth.consoleRedirect, pkce: pkce)
        await open(url)
        guard let pasted = await promptForCode(url),
              !pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return .failed("Claude sign-in was cancelled")
        }
        return await finishLogin(
            rawCode: pasted, pkce: pkce, redirectURI: ClaudeOAuth.consoleRedirect)
    }

    /// Run the Claude sign-in with a REMOTE browser + redirect capture (remote agent sign-in,
    /// docs/REMOTE_AGENT_LOGIN.md): the initiating device opens the consent URL and captures the
    /// redirect — on its own loopback when it bound a port (the browser runs on the device, so
    /// `localhost` in the redirect resolves there), else via Anthropic's console paste-back page.
    /// This host keeps everything secret: PKCE, the exchange, persistence. `capture` suspends for
    /// the whole browser round-trip; the login timeout backstops an abandoned attempt.
    public func loginRemotely(
        boundLoopbackPort: UInt16?, capture: @escaping RemoteLoginCapture
    ) async -> LoginResult {
        await acquireOperation()
        defer { releaseOperation() }

        let pkce = ClaudeOAuth.PKCE.generate()
        let redirectURI: String
        let captureSpec: RemoteLoginChallenge.Capture
        if let port = boundLoopbackPort {
            redirectURI = "http://localhost:\(port)/callback"
            captureSpec = .loopback(port: port, path: "/callback")
        } else {
            redirectURI = ClaudeOAuth.consoleRedirect
            captureSpec = .pasteCode
        }
        let challenge = RemoteLoginChallenge(
            authorizeURL: ClaudeOAuth.authorizeURL(redirectURI: redirectURI, pkce: pkce),
            capture: captureSpec)

        guard let captured = await remoteCaptureWithDeadline(
            challenge, capture: capture, timeoutNanos: loginTimeoutNanos)
        else { return .failed("Claude sign-in was cancelled") }
        // Loopback captures carry the redirect's state; verify it binds to THIS attempt. A
        // pasted `code#state` blob rides whole in `code` (state nil) — `finishLogin` parses it,
        // exactly as the local paste fallback does.
        if let state = captured.state, state != pkce.state {
            return .failed("Claude sign-in response did not match this request")
        }
        return await finishLogin(rawCode: captured.code, pkce: pkce, redirectURI: redirectURI)
    }

    /// Exchange the captured code and persist the resulting credential.
    private func finishLogin(
        rawCode: String, pkce: ClaudeOAuth.PKCE, redirectURI: String
    ) async -> LoginResult {
        let json: String
        do {
            json = try await oauth.exchange(rawCode: rawCode, pkce: pkce, redirectURI: redirectURI)
        } catch {
            return .failed(Self.loginErrorMessage(error))
        }
        guard ClaudeLoginKeychain.isValidLogin(json),
              let expiry = ClaudeLoginKeychain.expiresAt(json),
              expiry > now().timeIntervalSince1970 * 1_000,
              store.write(json)
        else {
            return .failed("Claude signed in, but Nucleic could not store the credential")
        }
        rejected = nil
        reportedLoginRequired = nil
        return .connected
    }

    /// Open a URL in the browser via the injected opener, or `open(1)` when none was supplied.
    private func open(_ url: URL) async {
        if let openURL {
            openURL(url)
            return
        }
        #if os(macOS)
        let handle = try? await processHost.launch(ProcessSpec(
            executable: "/usr/bin/open", args: [url.absoluteString],
            cwd: FileManager.default.homeDirectoryForCurrentUser.path, stdinMode: .closed))
        handle?.closeStdin()
        #endif
    }

    /// A user-facing sign-in error that never leaks an OAuth URL or token.
    private static func loginErrorMessage(_ error: Error) -> String {
        if let oauthError = error as? ClaudeOAuth.OAuthError {
            return "Claude sign-in did not complete — \(oauthError.description)"
        }
        return "Claude sign-in did not complete"
    }

    // MARK: - Pure parsing (shared with tests)

    /// The plugin's credential-file read (A2 P10).
    static func refreshMaterial(from json: String) -> RefreshMaterial? {
        ClaudeCredentialFile().refreshMaterial(json)
    }

    static func needsRefresh(
        expiresAt: Double, now: Date, leeway: TimeInterval = 30 * 60
    ) -> Bool {
        expiresAt <= (now.timeIntervalSince1970 + leeway) * 1_000
    }

    // MARK: - Operation gate

    private func acquireOperation() async {
        if !operationInProgress {
            operationInProgress = true
            return
        }
        await withCheckedContinuation { continuation in
            operationWaiters.append(continuation)
        }
    }

    private func releaseOperation() {
        if operationWaiters.isEmpty {
            operationInProgress = false
        } else {
            operationWaiters.removeFirst().resume()
        }
    }
}
