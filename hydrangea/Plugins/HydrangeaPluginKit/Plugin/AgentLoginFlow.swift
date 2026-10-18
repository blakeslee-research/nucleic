import Foundation
import HydrangeaProtocol

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A provider's subscription sign-in, as data and codecs a host can drive
/// (hydrangea/docs/HYDRANGEA_PLUGINS_A2_PLAN.md, slice P10, owner decision 4).
///
/// The plugin owns the protocol half: the PKCE material, the consent URL, the token-endpoint
/// requests and their decoders, and the provider's credential-file format. The host owns everything
/// with a side effect or a product word: opening the browser, the loopback listener or paste prompt,
/// remote capture, where the credential is stored (a keychain, a secret store, a file), refresh
/// scheduling and the user-facing messages. A headless host that only needs to keep a login fresh
/// calls ``refreshRequest(refreshToken:)``, sends it, and lands ``decodeRefresh(_:now:refreshToken:)``
/// through ``credentialFile``.
///
/// Every method is pure; ``exchange(code:pkce:redirectURI:transport:now:)`` and
/// ``refresh(refreshToken:transport:now:)`` below add one HTTP round-trip over a host transport.
public protocol AgentLoginFlow: Sendable {
    /// The credential kind the flow mints, as the credential mesh names it.
    var credentialKind: CredentialKind { get }
    /// Where the provider's client lets the browser come back.
    var redirect: AgentLoginRedirect { get }
    /// The provider's credential-file format.
    var credentialFile: any AgentCredentialFileCodec { get }

    /// Fresh PKCE and anti-forgery material for one attempt.
    func makePKCE() -> AgentLoginPKCE
    /// The consent URL to open in a browser.
    func authorizationURL(pkce: AgentLoginPKCE, redirectURI: String) -> URL
    /// The token-endpoint request exchanging an authorization code. `code` is what the redirect or
    /// the user returned; a provider whose paste page appends the state checks it here and throws
    /// ``AgentLoginError/stateMismatch``.
    func exchangeRequest(code: String, pkce: AgentLoginPKCE, redirectURI: String) throws
        -> URLRequest
    /// The credential-file body for a successful exchange response, or nil when it is unusable.
    func decodeExchange(_ body: Data, now: Date) -> String?
    /// The token-endpoint request rotating `refreshToken`.
    func refreshRequest(refreshToken: String) throws -> URLRequest
    /// The credential-file body for a successful refresh response, or nil when it is unusable. A
    /// response that omits the refresh token keeps `refreshToken` (the lineage is unchanged).
    func decodeRefresh(_ body: Data, now: Date, refreshToken: String) -> String?
    /// Whether an HTTP status on a refresh means the refresh token itself was rejected, so only a new
    /// sign-in restores the login.
    func refreshRejected(status: Int) -> Bool
}

/// PKCE (RFC 7636, S256) plus the anti-forgery `state`, and an OIDC `nonce` where the provider binds
/// its id_token to one.
public struct AgentLoginPKCE: Sendable, Equatable {
    public let verifier: String
    public let challenge: String
    public let state: String
    public let nonce: String?

    public init(verifier: String, challenge: String, state: String, nonce: String? = nil) {
        self.verifier = verifier
        self.challenge = challenge
        self.state = state
        self.nonce = nonce
    }
}

/// The redirects a provider's public client accepts. The host binds the listener; the flow only
/// says what URI to send.
public struct AgentLoginRedirect: Sendable, Equatable {
    /// The loopback host spelling the client registered (`localhost` or `127.0.0.1`).
    public let loopbackHost: String
    /// The callback path on the loopback.
    public let loopbackPath: String
    /// The one port the client allows, or nil when any bound port is accepted (RFC 8252 §7.3).
    public let fixedPort: UInt16?
    /// A provider-hosted page that shows the code for the user to paste back, if the client has one.
    public let pasteRedirectURI: String?

    public init(
        loopbackHost: String, loopbackPath: String, fixedPort: UInt16? = nil,
        pasteRedirectURI: String? = nil
    ) {
        self.loopbackHost = loopbackHost
        self.loopbackPath = loopbackPath
        self.fixedPort = fixedPort
        self.pasteRedirectURI = pasteRedirectURI
    }

    /// The loopback redirect URI for a bound `port`.
    public func loopbackURI(port: UInt16) -> String {
        "http://\(loopbackHost):\(port)\(loopbackPath)"
    }
}

/// A provider's credential file: the JSON a CLI keeps its login in, which the host stores and
/// reconciles across devices by freshness.
public protocol AgentCredentialFileCodec: Sendable {
    /// Where the provider's CLI keeps the file, relative to its home directory.
    var homeRelativePath: String { get }
    /// Whether `json` is a login the CLI would use: never propagate one that is not.
    func isValidLogin(_ json: String) -> Bool
    /// The freshness stamp newest-wins compares, in the format's own unit, or nil.
    func freshness(_ json: String) -> Double?
    /// Whether `candidate` should replace `current` under the format's newest-wins rule.
    func shouldReplace(candidate: String, current: String?) -> Bool
    /// The refresh token a login carries, or nil.
    func refreshToken(_ json: String) -> String?
}

/// Why an exchange failed. Descriptions are product-neutral; a host adds its own wording.
public enum AgentLoginError: Error, CustomStringConvertible, Equatable, Sendable {
    case network(String)
    case httpStatus(Int, String)
    case malformedResponse
    case stateMismatch

    public var description: String {
        switch self {
        case .network(let m): return "Network error: \(m)"
        case .httpStatus(let code, _): return "Sign-in server returned HTTP \(code)"
        case .malformedResponse: return "Sign-in server returned an unexpected response"
        case .stateMismatch: return "Sign-in response did not match this request"
        }
    }
}

/// The result of a refresh. A rejected refresh token is a dead lineage (sign in again); anything
/// else leaves the current credential usable and may succeed later.
public enum AgentLoginRefreshOutcome: Sendable, Equatable {
    case refreshed(String)
    case invalidGrant
    case transientFailure
}

/// One HTTP round-trip, supplied by the host so the flow never owns a network stack.
public typealias AgentLoginTransport =
    @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

extension AgentLoginFlow {
    /// Send `request` and return the body of a 2xx response; anything else throws
    /// ``AgentLoginError``.
    public static func send(_ request: URLRequest, over transport: AgentLoginTransport)
        async throws -> Data
    {
        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await transport(request)
        } catch {
            throw AgentLoginError.network(String(describing: error))
        }
        guard (200..<300).contains(response.statusCode) else {
            throw AgentLoginError.httpStatus(
                response.statusCode, String(decoding: data, as: UTF8.self))
        }
        return data
    }

    /// Exchange an authorization code for the credential-file body.
    public func exchange(
        code: String, pkce: AgentLoginPKCE, redirectURI: String,
        transport: AgentLoginTransport, now: Date
    ) async throws -> String {
        let request = try exchangeRequest(code: code, pkce: pkce, redirectURI: redirectURI)
        let data = try await Self.send(request, over: transport)
        guard let json = decodeExchange(data, now: now) else {
            throw AgentLoginError.malformedResponse
        }
        return json
    }

    /// Rotate `refreshToken`. Never throws: a rejected token is ``AgentLoginRefreshOutcome/invalidGrant``,
    /// everything else that fails is ``AgentLoginRefreshOutcome/transientFailure``.
    public func refresh(
        refreshToken: String, transport: AgentLoginTransport, now: Date
    ) async -> AgentLoginRefreshOutcome {
        let data: Data
        do {
            data = try await Self.send(refreshRequest(refreshToken: refreshToken), over: transport)
        } catch AgentLoginError.httpStatus(let status, _) where refreshRejected(status: status) {
            return .invalidGrant
        } catch {
            return .transientFailure
        }
        guard let json = decodeRefresh(data, now: now, refreshToken: refreshToken) else {
            return .transientFailure
        }
        return .refreshed(json)
    }
}
