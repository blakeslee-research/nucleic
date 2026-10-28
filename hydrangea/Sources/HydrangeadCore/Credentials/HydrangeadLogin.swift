import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol

/// A provider sign-in on a host with no browser (D1 slice 5b, the headless half of A2 P10).
///
/// The plugin's ``AgentLoginFlow`` supplies the consent URL, the token request and the credential
/// file; this drives them with a person in the middle. ``begin(provider:redirectPort:)`` makes the
/// PKCE material and the URL to open on any machine with a browser; the person signs in there and
/// brings back what the browser got, and ``complete(_:pasted:)`` turns it into a stored login.
///
/// What comes back depends on the provider's client (``AgentLoginRedirect``):
///
/// - a client with a hosted paste page (`pasteRedirectURI`) shows the authorization code on that
///   page, and the person pastes the code;
/// - a client that only redirects to the loopback sends the browser to an address that will not
///   load on the machine the person is sitting at, and the person pastes that whole address from
///   the browser's address bar, which carries the code and the state.
///
/// Either way a bare code is accepted too. No provider's flow here has a device-authorization
/// grant, so there is no device-code mode to offer.
public struct HydrangeadLogin: Sendable {
    /// One attempt: the material ``HydrangeadLogin/complete(_:pasted:)`` needs to finish it.
    public struct Attempt: Sendable {
        public let provider: HydrangeadLoginProvider
        public let pkce: AgentLoginPKCE
        public let redirectURI: String
        /// The consent URL to open in a browser.
        public let authorizationURL: URL
        /// What the person is asked to bring back.
        public let paste: Paste

        public enum Paste: Sendable, Equatable {
            /// The provider's page displays a code.
            case code
            /// The browser is redirected to an address that will not load; the person copies it.
            case redirectAddress(String)
        }
    }

    public enum Failure: Error, CustomStringConvertible, Equatable {
        case denied(String)
        case missingCode
        case stateMismatch
        case exchange(String)
        case unusable
        case store(String)

        public var description: String {
            switch self {
            case .denied(let why): return "the provider refused the sign-in: \(why)"
            case .missingCode:
                return "nothing to exchange: paste the code the page shows, or the whole address the browser was sent to"
            case .stateMismatch: return "the pasted response belongs to a different sign-in attempt"
            case .exchange(let why): return "the sign-in could not be completed: \(why)"
            case .unusable: return "the provider's reply was not a usable login"
            case .store(let why): return why
            }
        }
    }

    public let store: HydrangeadCredentialStore
    private let transport: AgentLoginTransport
    private let now: @Sendable () -> Date

    public init(
        store: HydrangeadCredentialStore,
        transport: @escaping AgentLoginTransport = HydrangeadLoginTransport.live(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.transport = transport
        self.now = now
    }

    /// Start an attempt. `redirectPort` names the loopback port a client that accepts any port is
    /// sent to (nothing listens there; the person copies the address). Nil picks a high one.
    public func begin(provider: HydrangeadLoginProvider, redirectPort: UInt16? = nil) -> Attempt {
        let flow = provider.flow
        let redirect = flow.redirect
        let redirectURI: String
        let paste: Attempt.Paste
        if let hosted = redirect.pasteRedirectURI {
            redirectURI = hosted
            paste = .code
        } else {
            let port = redirect.fixedPort ?? redirectPort ?? UInt16.random(in: 49152...65000)
            redirectURI = redirect.loopbackURI(port: port)
            paste = .redirectAddress(redirectURI)
        }
        let pkce = flow.makePKCE()
        return Attempt(
            provider: provider, pkce: pkce, redirectURI: redirectURI,
            authorizationURL: flow.authorizationURL(pkce: pkce, redirectURI: redirectURI),
            paste: paste)
    }

    /// The authorization code in what the person pasted: a redirect address (or its query), or the
    /// code itself. A state that came back must be the attempt's own.
    static func code(from pasted: String, expectedState: String) throws -> String {
        let text = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Failure.missingCode }
        let looksLikeAddress = text.contains("://") || text.hasPrefix("?") || text.contains("code=")
        guard looksLikeAddress else { return text }
        let query: String
        if let mark = text.firstIndex(of: "?") {
            query = String(text[text.index(after: mark)...])
        } else if text.contains("://") {
            query = ""
        } else {
            query = text
        }
        // Parsed by hand: whatever was pasted must never trap a component setter, and a form-style
        // `+` is a space.
        let fields =
            (query.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
            .split(separator: "&")
        var items: [String: String] = [:]
        for field in fields {
            let pair = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let name = pair.first.flatMap({ String($0).removingPercentEncoding }),
                items[name] == nil
            else { continue }
            let raw = pair.count > 1 ? String(pair[1]).replacingOccurrences(of: "+", with: " ") : ""
            items[name] = raw.removingPercentEncoding ?? raw
        }
        func value(_ name: String) -> String? { items[name] }
        if let error = value("error") {
            throw Failure.denied(value("error_description") ?? error)
        }
        if let state = value("state"), state != expectedState { throw Failure.stateMismatch }
        guard let code = value("code"), !code.isEmpty else { throw Failure.missingCode }
        return code
    }

    /// Exchange what the person pasted, check the result is a login the provider's CLI would use,
    /// and store it. A new sign-in clears a `needsLogin` mark.
    @discardableResult
    public func complete(_ attempt: Attempt, pasted: String) async throws -> CredentialKind {
        let provider = attempt.provider
        let code = try Self.code(from: pasted, expectedState: attempt.pkce.state)
        let json: String
        do {
            json = try await provider.flow.exchange(
                code: code, pkce: attempt.pkce, redirectURI: attempt.redirectURI,
                transport: transport, now: now())
        } catch AgentLoginError.stateMismatch {
            throw Failure.stateMismatch
        } catch {
            throw Failure.exchange(String(describing: error))
        }
        guard provider.flow.credentialFile.isValidLogin(json) else { throw Failure.unusable }
        let moment = now().timeIntervalSince1970
        do {
            try store.write(json, kind: provider.kind)
            try store.setStatus(
                .init(state: .signedIn, refreshedAt: moment, attemptedAt: moment), kind: provider.kind)
        } catch {
            throw Failure.store(String(describing: error))
        }
        // The CLI's copy of the previous login is stale now. Only the daemon home's login file goes:
        // the session homes live elsewhere and the next pass copies the new login into each, so a
        // running container's mount keeps pointing at a live directory.
        let home = store.homeDirectory(provider.kind)
        let name = (provider.flow.credentialFile.homeRelativePath as NSString).lastPathComponent
        try? FileManager.default.removeItem(at: home.appendingPathComponent(name))
        if (try? FileManager.default.contentsOfDirectory(atPath: home.path))?.isEmpty == true {
            try? FileManager.default.removeItem(at: home)
        }
        return provider.kind
    }
}
