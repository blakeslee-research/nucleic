import Foundation
import HydrangeaPluginGrok

/// Mediates Grok subscription sign-in for Nucleic — the Grok counterpart to
/// ``ClaudeCredentialBroker`` and ``CodexCredentialBroker``. Nucleic drives the OAuth flow itself,
/// so no external `grok login` terminal step is required.
///
/// ``loginInteractively()`` runs Authorization-Code-with-PKCE through ``GrokOAuth``: it binds an
/// *ephemeral* loopback (x.ai registers `127.0.0.1:<any>/callback` per RFC 8252, unlike Codex's one
/// fixed port), opens x.ai's consent page in the browser, exchanges the code, and merges the result
/// into `~/.grok/auth.json` — the file the host, every containerized `grok`, and the Hydrangea
/// credential mesh reconcile (``GrokAuthFile``). The CLI hot-reloads that file, so a login takes
/// effect without restarting anything.
///
/// Per-turn refresh stays where it already works: the containerized `grok` rotates `auth.json` in
/// place and ``SessionController`` mirrors it back host-side, so this broker only owns the initial
/// sign-in.
///
/// Calls are actor-isolated and serialized by an explicit FIFO gate so two sign-ins can't race the
/// single credential file.
public actor GrokCredentialBroker {
    public enum LoginResult: Sendable, Equatable {
        case connected
        case failed(String)
    }

    /// Opens a URL in the user's browser. Injected by the app (`NSWorkspace`); defaults to `open(1)`.
    public typealias URLOpener = @Sendable (URL) -> Void

    /// Proves a freshly-exchanged credential is live before it touches disk: returns a
    /// user-facing rejection message, or nil to persist. The default is ``liveCheck``; tests
    /// inject a stub so the flow is exercised without calling x.ai.
    public typealias CredentialCheck = @Sendable (String) async -> String?

    private let oauth: GrokOAuth
    private let processHost: ProcessHost
    private let openURL: URLOpener?
    private let validate: CredentialCheck
    private let now: @Sendable () -> Date
    private let loginTimeoutNanos: UInt64
    /// Where the login lands — `~/.grok/auth.json` in production; overridable for tests.
    private let authFileURL: URL
    private var operationInProgress = false
    private var operationWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        oauth: GrokOAuth = GrokOAuth(),
        processHost: ProcessHost = ProcessHost(),
        openURL: URLOpener? = nil,
        validate: @escaping CredentialCheck = GrokCredentialBroker.liveCheck,
        now: @escaping @Sendable () -> Date = { Date() },
        loginTimeoutNanos: UInt64 = 10 * 60 * 1_000_000_000,
        authFileURL: URL = GrokAuthFile.hostAuthFileURL
    ) {
        self.oauth = oauth
        self.processHost = processHost
        self.openURL = openURL
        self.validate = validate
        self.now = now
        self.loginTimeoutNanos = loginTimeoutNanos
        self.authFileURL = authFileURL
    }

    /// Run the Grok subscription sign-in end to end inside Nucleic and persist `~/.grok/auth.json`.
    public func loginInteractively() async -> LoginResult {
        await acquireOperation()
        defer { releaseOperation() }

        #if canImport(Network)
        guard let loopback = OAuthLoopback.start(path: GrokOAuth.loopbackPath) else {
            return .failed(
                "Nucleic could not open the Grok sign-in listener on this Mac. Quit any running "
                + "`grok login` and try again.")
        }
        defer { loopback.stop() }

        let pkce = GrokOAuth.PKCE.generate()
        // x.ai binds the code to the exact redirect, so the port we bound has to be the port we
        // advertise — hence building this from the listener rather than a constant.
        let redirectURI = GrokOAuth.redirectURI(port: loopback.port)
        await open(GrokOAuth.authorizeURL(pkce: pkce, redirectURI: redirectURI))

        let callback: OAuthLoopback.Callback
        do {
            callback = try await loopback.waitForCallback(
                timeout: Double(loginTimeoutNanos) / 1_000_000_000)
        } catch {
            return .failed("Grok sign-in did not complete")
        }
        guard callback.state == pkce.state else {
            return .failed("Grok sign-in response did not match this request")
        }
        return await finish(code: callback.code, pkce: pkce, redirectURI: redirectURI)
        #else
        return .failed("Grok sign-in is not available on this platform")
        #endif
    }

    /// Run the Grok sign-in with a REMOTE browser + redirect capture (remote agent sign-in,
    /// docs/REMOTE_AGENT_LOGIN.md). The browser runs on the initiating device, so that device must
    /// have bound a loopback port for the redirect to land on (it reports what it bound in
    /// `agentLoginBegin`). Any port will do — x.ai accepts an RFC 8252 loopback redirect — but
    /// there is no paste-code fallback: x.ai has no console-redirect equivalent to Claude's, so a
    /// device that couldn't bind fails the attempt with a clear message rather than hanging.
    ///
    /// This host keeps PKCE, the exchange, and persistence; `capture` suspends for the browser
    /// round-trip, backstopped by the login timeout. Needing no local loopback, it works on Linux
    /// runners too.
    public func loginRemotely(
        boundLoopbackPort: UInt16?, capture: @escaping RemoteLoginCapture
    ) async -> LoginResult {
        await acquireOperation()
        defer { releaseOperation() }

        guard let port = boundLoopbackPort else {
            return .failed(
                "Grok sign-in needs your device to listen for the redirect and it couldn't — "
                + "try again, or sign in on the Mac.")
        }
        let pkce = GrokOAuth.PKCE.generate()
        let redirectURI = GrokOAuth.redirectURI(port: port)
        let challenge = RemoteLoginChallenge(
            authorizeURL: GrokOAuth.authorizeURL(pkce: pkce, redirectURI: redirectURI),
            capture: .loopback(port: port, path: GrokOAuth.loopbackPath))

        guard let captured = await remoteCaptureWithDeadline(
            challenge, capture: capture, timeoutNanos: loginTimeoutNanos)
        else { return .failed("Grok sign-in was cancelled") }
        guard captured.state == pkce.state else {
            return .failed("Grok sign-in response did not match this request")
        }
        return await finish(code: captured.code, pkce: pkce, redirectURI: redirectURI)
    }

    /// The half both flows share: exchange the code, prove the credential is live, then persist.
    private func finish(code: String, pkce: GrokOAuth.PKCE, redirectURI: String) async
        -> LoginResult
    {
        let json: String
        do {
            json = try await oauth.exchange(code: code, pkce: pkce, redirectURI: redirectURI)
        } catch {
            return .failed(Self.loginErrorMessage(error))
        }
        guard GrokAuthFile.isValidLogin(json) else {
            return .failed("Grok signed in, but Nucleic could not read the credential")
        }
        if let rejection = await validate(json) { return .failed(rejection) }
        // An explicit sign-in overwrites unconditionally: the user may be switching accounts, so a
        // later-expiring token for the *previous* account must not win the newest-wins comparison.
        guard GrokAuthFile.write(json, to: authFileURL, force: true) else {
            return .failed("Grok signed in, but Nucleic could not store the credential")
        }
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

    /// Prove the freshly-minted token is actually live before it touches disk, by making the one
    /// cheap authenticated call Nucleic already knows how to make (`GET /billing?format=credits`,
    /// the same endpoint that backs the usage readout). Only an outright rejection counts: any
    /// other outcome — offline, proxy down, an endpoint that moved — must not cost the user a
    /// perfectly good sign-in, so it persists and lets the first real turn be the judge.
    public static let liveCheck: CredentialCheck = { json in
        guard let token = GrokCredentialFormat.reconciledEntry(json)?["key"] as? String,
            !token.isEmpty
        else { return nil }
        do {
            _ = try await GrokUsageFetcher.fetch(token: token)
            return nil
        } catch GrokUsageError.http(401), GrokUsageError.http(403) {
            return "Grok signed in, but x.ai rejected the credential. Try signing in again."
        } catch {
            return nil
        }
    }

    private static func loginErrorMessage(_ error: Error) -> String {
        if let oauthError = error as? GrokOAuth.OAuthError {
            return "Grok sign-in did not complete — \(oauthError.description)"
        }
        return "Grok sign-in did not complete"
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
