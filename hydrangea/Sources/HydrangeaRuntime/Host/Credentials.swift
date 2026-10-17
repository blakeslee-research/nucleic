import Foundation
import HydrangeaProtocol

// MARK: - Credentials (HYDRANGEA_RUNTIME_PORT §3.2)

/// Provider credentials as a backend consumes them. Keyed by the SDK's `CredentialKind`, the same
/// vocabulary the mesh lands sealed credential material under, so a headless host can back this
/// port and its node's credential delegate with one store. Login and OAuth flows are not on the
/// port: they are interactive, and a headless host has no browser.
public protocol HydrangeaCredentialPort: Sendable {
    /// A short-lived bearer, refreshed by the host; nil = none (API-key mode or signed out). Safe to
    /// call per request.
    func freshAccessToken(_ kind: CredentialKind) async -> String?
    /// Env to merge into an agent process for `backend` at `placement`: API keys, tokens, and
    /// `*_HOME` paths pointing at host-materialized auth files. Never includes a refresh token.
    func agentEnvironment(for backend: BackendID, placement: WorkspacePlacement) async throws
        -> [String: String]
    /// A provider plan fact the adapter needs (for example a plan tier that gates an effort level).
    func subscriptionPlan(_ kind: CredentialKind) async -> String?
    /// A static API key for `kind` (`.openAIAPIKey`, `.xaiAPIKey`, `.anthropicAPIKey`), read when a
    /// request needs it; nil = none. Short-lived by use, not by nature: callers read per request and
    /// never persist, log or place the value in a lease. Refresh tokens are never exposed here.
    /// Defaulted: a host with no stored keys answers nil.
    func secret(_ kind: CredentialKind) async -> String?
}

extension HydrangeaCredentialPort {
    public func secret(_ kind: CredentialKind) async -> String? { nil }
}
