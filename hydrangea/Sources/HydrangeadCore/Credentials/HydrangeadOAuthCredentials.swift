import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// One provider's sign-in as the daemon holds it: the plugin's name and the plugin's
/// ``AgentLoginFlow``. Every provider fact (endpoints, client ids, redirect shapes, the credential
/// file's format) is the plugin's; the daemon only stores what the flow returns.
public struct HydrangeadLoginProvider: Sendable {
    public let name: String
    public let flow: any AgentLoginFlow

    public var kind: CredentialKind { flow.credentialKind }

    public init(name: String, flow: any AgentLoginFlow) {
        self.name = name
        self.flow = flow
    }

    /// The providers this build links: every linked plugin manifest that vends a login flow.
    public static var linked: [HydrangeadLoginProvider] {
        HydrangeadPluginRegistry.linkedManifests.compactMap { manifest in
            manifest.loginFlow.map { HydrangeadLoginProvider(name: manifest.name, flow: $0) }
        }
    }
}

/// The one HTTP round trip a login or refresh makes.
public enum HydrangeadLoginTransport {
    /// A `URLSession` round trip. `endpointOverride` (`scheme://host[:port]`) replaces the origin of
    /// every request and keeps its path and query: it points a daemon at a stand-in token server
    /// (tests, an air-gapped relay) without the daemon knowing any provider's endpoint.
    public static func live(endpointOverride: String? = nil) -> AgentLoginTransport {
        { request in
            var request = request
            if let endpointOverride { request = redirected(request, to: endpointOverride) }
            if request.timeoutInterval > 30 || request.timeoutInterval <= 0 {
                request.timeoutInterval = 30
            }
            let sending = request
            return try await withCheckedThrowingContinuation { continuation in
                let task = URLSession.shared.dataTask(with: sending) { data, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let http = response as? HTTPURLResponse else {
                        continuation.resume(throwing: AgentLoginError.malformedResponse)
                        return
                    }
                    continuation.resume(returning: (data ?? Data(), http))
                }
                task.resume()
            }
        }
    }

    /// `request` with its scheme, host and port taken from `origin`.
    static func redirected(_ request: URLRequest, to origin: String) -> URLRequest {
        guard let url = request.url, var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            let target = URLComponents(string: origin), target.host != nil
        else { return request }
        components.scheme = target.scheme ?? components.scheme
        components.host = target.host
        components.port = target.port
        var redirected = request
        redirected.url = components.url
        return redirected
    }
}

extension HydrangeadConfiguration {
    /// The credential files of this configuration's node.
    public var credentialStore: HydrangeadCredentialStore {
        HydrangeadCredentialStore(directory: secretsDirectory)
    }

    /// The transport logins and refreshes go over: the network, or the stand-in server
    /// `credentials.endpointOverride` names.
    public var loginTransport: AgentLoginTransport {
        HydrangeadLoginTransport.live(endpointOverride: credentials.endpointOverride)
    }

    /// The OAuth logins this configuration's daemon keeps.
    public func makeOAuthCredentials(
        log: @escaping @Sendable (String) -> Void = { message in
            FileHandle.standardError.write(Data("hydrangead: credentials: \(message)\n".utf8))
        }
    ) -> HydrangeadOAuthCredentials {
        HydrangeadOAuthCredentials(
            store: credentialStore, transport: loginTransport,
            refreshAfter: credentials.refreshAfterSeconds, log: log)
    }
}

/// What a refresh pass did for one kind.
public enum HydrangeadRefreshOutcome: Sendable, Equatable {
    /// No usable stored login: a kind that was never signed in, or whose file is not a login.
    case notSignedIn
    /// Nothing was due: the stored login is fresh enough.
    case current
    /// A refresh succeeded and the file was rewritten.
    case refreshed
    /// The provider rejected the refresh token; only `hydrangead login` restores the kind.
    case needsLogin(String)
    /// The refresh failed for a reason that may pass (network, a 5xx); the current login stays.
    case failed(String)
}

/// The daemon's OAuth credentials: the stored provider logins of the kinds the linked plugins sign
/// in (``HydrangeadLoginProvider/linked``), kept fresh through each plugin's own
/// `AgentLoginFlow.refresh`.
///
/// - **Before a run.** The credential port asks ``ensureFresh(_:)``, which refreshes a kind whose
///   last refresh is older than `refreshAfter` and waits for it, so a run starts with a token the
///   provider will accept. Concurrent callers for one kind share one refresh (a rotating refresh
///   token must be spent once).
/// - **On a timer.** ``startTimer(interval:)`` makes the same pass for every kind on an interval,
///   so a daemon with no runs still keeps its logins alive.
/// - **A rejection is a state.** A rejected refresh token (the plugin's `refreshRejected`) marks
///   the kind `needsLogin` in its status file: the port stops serving it, `--check` says so, and
///   only a new sign-in clears it. A transient failure leaves the login in use and retries after
///   `retryBackoff`.
/// - **A CLI that refreshed its own copy wins.** For a provider whose CLI reads its login from a
///   home directory the daemon keeps (``home(for:)``), a copy there that the provider's codec
///   judges newer than the stored one is adopted before anything is refreshed, so the daemon never
///   spends a refresh token the CLI already rotated away.
public actor HydrangeadOAuthCredentials {
    public static let defaultRefreshAfter: TimeInterval = 3600
    public static let defaultRetryBackoff: TimeInterval = 60

    public nonisolated let store: HydrangeadCredentialStore
    public nonisolated let providers: [HydrangeadLoginProvider]
    private let transport: AgentLoginTransport
    private let now: @Sendable () -> Date
    private let refreshAfter: TimeInterval
    private let retryBackoff: TimeInterval
    private let log: @Sendable (String) -> Void
    private var inFlight: [String: Task<HydrangeadRefreshOutcome, Never>] = [:]
    private var timer: Task<Void, Never>?

    public init(
        store: HydrangeadCredentialStore,
        providers: [HydrangeadLoginProvider] = HydrangeadLoginProvider.linked,
        transport: @escaping AgentLoginTransport = HydrangeadLoginTransport.live(),
        refreshAfter: TimeInterval = HydrangeadOAuthCredentials.defaultRefreshAfter,
        retryBackoff: TimeInterval = HydrangeadOAuthCredentials.defaultRetryBackoff,
        now: @escaping @Sendable () -> Date = { Date() },
        log: @escaping @Sendable (String) -> Void = { message in
            FileHandle.standardError.write(Data("hydrangead: credentials: \(message)\n".utf8))
        }
    ) {
        self.store = store
        self.providers = providers
        self.transport = transport
        self.refreshAfter = refreshAfter
        self.retryBackoff = retryBackoff
        self.now = now
        self.log = log
    }

    public nonisolated func provider(for kind: CredentialKind) -> HydrangeadLoginProvider? {
        providers.first { $0.kind == kind }
    }

    // MARK: Reading

    /// The stored login of `kind`, refreshed first when due, or nil when the kind is not signed in
    /// or needs a new sign-in. A transient refresh failure still serves the stored login.
    public func credential(for kind: CredentialKind) async -> String? {
        switch await ensureFresh(kind) {
        case .notSignedIn, .needsLogin: return nil
        case .current, .refreshed, .failed: break
        }
        guard let provider = provider(for: kind), let json = store.read(kind),
            provider.flow.credentialFile.isValidLogin(json)
        else { return nil }
        return json
    }

    /// The directory a provider CLI is pointed at to find the kind's login, with the stored login
    /// written into it, or nil when the kind has no usable login.
    public func home(for kind: CredentialKind) async -> URL? {
        guard let json = await credential(for: kind), let provider = provider(for: kind) else {
            return nil
        }
        return materialize(json, for: provider)
    }

    // MARK: Refreshing

    /// Refresh `kind` if it is due; with `force`, whether or not it is.
    @discardableResult
    public func ensureFresh(_ kind: CredentialKind, force: Bool = false) async
        -> HydrangeadRefreshOutcome
    {
        if let running = inFlight[kind.rawValue] { return await running.value }
        let task = Task { await self.pass(kind, force: force) }
        inFlight[kind.rawValue] = task
        let outcome = await task.value
        inFlight[kind.rawValue] = nil
        return outcome
    }

    /// One pass over every kind the plugins sign in.
    @discardableResult
    public func refreshAll(force: Bool = false) async -> [(HydrangeadLoginProvider, HydrangeadRefreshOutcome)] {
        var results: [(HydrangeadLoginProvider, HydrangeadRefreshOutcome)] = []
        for provider in providers {
            results.append((provider, await ensureFresh(provider.kind, force: force)))
        }
        return results
    }

    /// Start the periodic pass. A second call replaces the first.
    public func startTimer(interval: TimeInterval) {
        timer?.cancel()
        let nanoseconds = UInt64(max(interval, 1) * 1_000_000_000)
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: nanoseconds)
                guard !Task.isCancelled, let self else { return }
                await self.refreshAll()
            }
        }
    }

    public func stopTimer() {
        timer?.cancel()
        timer = nil
    }

    private func pass(_ kind: CredentialKind, force: Bool) async -> HydrangeadRefreshOutcome {
        guard let provider = provider(for: kind) else { return .notSignedIn }
        let codec = provider.flow.credentialFile
        guard var current = store.read(kind), codec.isValidLogin(current) else { return .notSignedIn }
        let moment = now()
        let seconds = moment.timeIntervalSince1970

        // A CLI that refreshed the copy it was handed is ahead of the stored login.
        if let adopted = adoptCLICopy(for: provider, current: current) {
            current = adopted
            record(
                .init(state: .signedIn, refreshedAt: seconds, attemptedAt: seconds, detail: nil),
                provider)
        }
        // Every session's copy follows the stored login, so none starts from a rotated-away token.
        followStoredLogin(current, for: provider)

        var status = store.status(kind)
        if let rejected = status, rejected.state == .needsLogin {
            // A credential file written after the rejection is a new login (a copy, a migration).
            let written = store.modificationDate(kind)?.timeIntervalSince1970 ?? 0
            if written > (rejected.attemptedAt ?? 0) {
                status = nil
            } else {
                return .needsLogin(rejected.detail ?? "the refresh token was rejected")
            }
        }

        let last = status?.refreshedAt ?? store.modificationDate(kind)?.timeIntervalSince1970 ?? 0
        if !force {
            if let attempted = status?.attemptedAt, let detail = status?.detail,
                status?.state == .signedIn, seconds - attempted < retryBackoff, attempted > last
            {
                return .failed(detail)
            }
            guard seconds - last >= refreshAfter else { return .current }
        }

        guard let refreshToken = codec.refreshToken(current) else {
            let detail = "the stored login carries no refresh token"
            record(.init(state: .needsLogin, refreshedAt: status?.refreshedAt, attemptedAt: seconds, detail: detail), provider)
            return .needsLogin(detail)
        }
        switch await provider.flow.refresh(refreshToken: refreshToken, transport: transport, now: moment) {
        case .refreshed(let json):
            guard codec.isValidLogin(json) else {
                let detail = "the provider's refresh response was not a usable login"
                record(.init(state: .signedIn, refreshedAt: status?.refreshedAt ?? last, attemptedAt: seconds, detail: detail), provider)
                log("\(provider.name): \(detail)")
                return .failed(detail)
            }
            do {
                try store.write(json, kind: kind)
            } catch {
                let detail = "cannot store the refreshed login: \(error)"
                log("\(provider.name): \(detail)")
                return .failed(detail)
            }
            record(.init(state: .signedIn, refreshedAt: seconds, attemptedAt: seconds, detail: nil), provider)
            // The CLI's copy follows the stored login, so it never starts from a rotated-away token.
            if FileManager.default.fileExists(atPath: homeFile(for: provider).path) {
                _ = materialize(json, for: provider)
            }
            followStoredLogin(json, for: provider)
            return .refreshed
        case .invalidGrant:
            let detail = "the provider rejected the refresh token"
            record(.init(state: .needsLogin, refreshedAt: status?.refreshedAt, attemptedAt: seconds, detail: detail), provider)
            log("\(provider.name): \(detail); run `hydrangead login \(provider.name)`")
            return .needsLogin(detail)
        case .transientFailure:
            let detail = "the last refresh attempt failed; the stored login stays in use"
            record(.init(state: .signedIn, refreshedAt: status?.refreshedAt ?? last, attemptedAt: seconds, detail: detail), provider)
            log("\(provider.name): \(detail)")
            return .failed(detail)
        }
    }

    // MARK: Files

    private nonisolated func homeFile(for provider: HydrangeadLoginProvider) -> URL {
        let name = (provider.flow.credentialFile.homeRelativePath as NSString).lastPathComponent
        return store.homeDirectory(provider.kind).appendingPathComponent(name)
    }

    /// Where the session containers' homes of `kind` live: `session-homes/<kind>/<session>/`, one
    /// per session, so no session reads another's CLI state. A sibling of `home/`, never inside
    /// the daemon's own CODEX_HOME/GROK_HOME, where Codex writes its rollouts under `sessions/`.
    public nonisolated func sessionHomesDirectory(_ kind: CredentialKind) -> URL {
        store.sessionHomesDirectory(kind)
    }

    /// The session's home of `kind`, or nil for an id that cannot name a directory.
    public nonisolated func sessionHomeDirectory(_ kind: CredentialKind, session: SessionID) -> URL? {
        let name = String(
            session.rawValue.map { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) ? $0 : "_" })
        guard !name.isEmpty, name != ".", name != ".." else { return nil }
        return sessionHomesDirectory(kind).appendingPathComponent(name, isDirectory: true)
    }

    /// The session's own home of `kind` with the stored login written into it, or nil when the
    /// kind has no usable login. A session container mounts it read-write; what the CLI refreshes
    /// there is adopted by the next pass.
    public func home(for kind: CredentialKind, session: SessionID) async -> URL? {
        guard let json = await credential(for: kind), let provider = provider(for: kind),
            let directory = sessionHomeDirectory(kind, session: session)
        else { return nil }
        let file = directory.appendingPathComponent(homeFileName(provider))
        if HydrangeadCredentialStore.text(at: file) != json {
            do {
                try HydrangeadCredentialStore.writeSecret(Data(json.utf8), to: file)
            } catch {
                log("\(provider.name): cannot write the session's login: \(error)")
                return nil
            }
        }
        return directory
    }

    /// Delete every home the session was given (it stopped; its container is gone).
    public nonisolated func discardHomes(of session: SessionID) {
        for provider in providers {
            guard let directory = sessionHomeDirectory(provider.kind, session: session) else { continue }
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private nonisolated func homeFileName(_ provider: HydrangeadLoginProvider) -> String {
        (provider.flow.credentialFile.homeRelativePath as NSString).lastPathComponent
    }

    /// The login files in the session homes of the provider's kind.
    private nonisolated func sessionHomeFiles(for provider: HydrangeadLoginProvider) -> [URL] {
        let homes = sessionHomesDirectory(provider.kind)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: homes.path)) ?? []
        return names.sorted().compactMap { name in
            var isDirectory: ObjCBool = false
            let directory = homes.appendingPathComponent(name, isDirectory: true)
            guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
                isDirectory.boolValue
            else { return nil }
            return directory.appendingPathComponent(homeFileName(provider))
        }
    }

    /// Write `json` where the provider's CLI will read it (when it differs from what is there).
    private func materialize(_ json: String, for provider: HydrangeadLoginProvider) -> URL? {
        let file = homeFile(for: provider)
        if HydrangeadCredentialStore.text(at: file) != json {
            do {
                try HydrangeadCredentialStore.writeSecret(Data(json.utf8), to: file)
            } catch {
                log("\(provider.name): cannot write the CLI's login: \(error)")
                return nil
            }
        }
        return file.deletingLastPathComponent()
    }

    /// Rewrite each session home whose copy the stored login is newer than (a refresh, an adopted
    /// copy, a new sign-in). A copy at least as new as the stored one is the CLI's and is left.
    private func followStoredLogin(_ json: String, for provider: HydrangeadLoginProvider) {
        let codec = provider.flow.credentialFile
        for file in sessionHomeFiles(for: provider) {
            let copy = HydrangeadCredentialStore.text(at: file)
            if copy == json { continue }
            if let copy, !codec.shouldReplace(candidate: json, current: copy) { continue }
            do {
                try HydrangeadCredentialStore.writeSecret(Data(json.utf8), to: file)
            } catch {
                log("\(provider.name): cannot write the session's login: \(error)")
            }
        }
    }

    /// The newest of the CLIs' copies (the daemon's home and every session home) when the plugin's
    /// codec judges it newer than `current`; stored first.
    private func adoptCLICopy(for provider: HydrangeadLoginProvider, current: String) -> String? {
        let codec = provider.flow.credentialFile
        var newest: String?
        for file in [homeFile(for: provider)] + sessionHomeFiles(for: provider) {
            guard let copy = HydrangeadCredentialStore.text(at: file),
                codec.shouldReplace(candidate: copy, current: newest ?? current)
            else { continue }
            newest = copy
        }
        guard let copy = newest else { return nil }
        do {
            try store.write(copy, kind: provider.kind)
            return copy
        } catch {
            log("\(provider.name): cannot adopt the CLI's login: \(error)")
            return nil
        }
    }

    private func record(_ status: HydrangeadCredentialStatus, _ provider: HydrangeadLoginProvider) {
        do {
            try store.setStatus(status, kind: provider.kind)
        } catch {
            log("\(provider.name): cannot record the login's status: \(error)")
        }
    }
}
