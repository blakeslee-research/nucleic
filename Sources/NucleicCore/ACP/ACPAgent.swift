import Foundation

/// Static profile for one **ACP** (Agent Client Protocol) coding agent — the invocation, auth,
/// and container-seeding facts that differ per agent, factored out so a single generic
/// [`ACPBackend`](ACPBackend.swift) can drive all of them. Every ACP agent speaks standards
/// JSON-RPC 2.0 over stdio with native `session/request_permission` approvals, so above the
/// process spawn they are identical (ADAPTERS §5); only these fields vary.
///
/// **Confidence:** Grok is validated against the shipped `grok agent stdio`; the three wrapper
/// agents (OpenCode/Hermes/Cursor) are pinned from each vendor's ACP docs (the `<bin> acp`
/// invocation is confirmed) but their auth env-var names / on-disk credential paths are
/// best-effort and marked 🔴 — re-pin from a live capture, exactly as Grok was (GROK_ADAPTER §6).
public struct ACPAgent: Sendable, Equatable {
    /// The backend identity this profile drives.
    public let backend: BackendID
    /// User-facing agent name (Settings, model catalog), e.g. "OpenCode".
    public let displayName: String
    /// CLI executable, resolved on PATH, e.g. "opencode".
    public let executable: String
    /// Arguments that put the CLI into ACP-server mode over stdio, e.g. `["acp"]`.
    public let launchArgs: [String]
    /// Model SKU the picker offers for this agent — the picker doubles as the backend selector
    /// (`BackendID.forModel`). A single SKU per wrapper agent (they're model-agnostic).
    public let sku: String
    /// `$HOME`-relative directories holding this agent's login/config, seeded into a per-session
    /// container home so a sandboxed run authenticates as the user (Codex/Grok analog,
    /// SessionController). Host runs inherit auth directly and never seed. 🔴 best-effort for the
    /// wrapper agents.
    public let containerHomeDirs: [String]
    /// Environment variables that, when present and non-blank, count as authenticated (checked
    /// before any on-disk credential). 🔴 names inferred for the wrapper agents.
    public let authEnvVars: [String]
    /// `$HOME`-relative credential file whose existence indicates a completed CLI login. 🔴 path
    /// inferred for the wrapper agents.
    public let credentialFile: String?

    public init(
        backend: BackendID, displayName: String, executable: String, launchArgs: [String],
        sku: String, containerHomeDirs: [String], authEnvVars: [String], credentialFile: String?
    ) {
        self.backend = backend
        self.displayName = displayName
        self.executable = executable
        self.launchArgs = launchArgs
        self.sku = sku
        self.containerHomeDirs = containerHomeDirs
        self.authEnvVars = authEnvVars
        self.credentialFile = credentialFile
    }

    /// xAI Grok Build — `grok agent stdio` (validated; GROK_ADAPTER).
    public static let grok = ACPAgent(
        backend: .grok, displayName: "Grok Build", executable: "grok",
        launchArgs: ["agent", "stdio"], sku: "grok-build",
        containerHomeDirs: [".grok"],
        authEnvVars: ["XAI_API_KEY", "GROK_CODE_XAI_API_KEY"],
        credentialFile: ".grok/config.toml")

    /// SST OpenCode — `opencode acp` (opencode.ai/docs/acp). Stores auth under
    /// `~/.local/share/opencode`; also honors provider keys (already forwarded).
    public static let opencode = ACPAgent(
        backend: .opencode, displayName: "OpenCode", executable: "opencode",
        launchArgs: ["acp"], sku: "opencode",
        containerHomeDirs: [".config/opencode", ".local/share/opencode"],
        authEnvVars: ["OPENCODE_API_KEY"],
        credentialFile: ".local/share/opencode/auth.json")

    /// Nous Research Hermes Agent — `hermes acp` (hermes-agent.nousresearch.com/docs). Model-
    /// agnostic (drives Claude/Codex under the hood), so it also honors those provider keys.
    public static let hermes = ACPAgent(
        backend: .hermes, displayName: "Hermes", executable: "hermes",
        launchArgs: ["acp"], sku: "hermes",
        containerHomeDirs: [".config/hermes", ".hermes"],
        authEnvVars: ["HERMES_API_KEY", "NOUS_API_KEY"],
        credentialFile: ".config/hermes/auth.json")

    /// Cursor CLI agent — `cursor-agent acp` (cursor.com/docs/cli/acp). Auth via `CURSOR_API_KEY`
    /// or `cursor-agent login`.
    public static let cursorAgent = ACPAgent(
        backend: .cursorAgent, displayName: "Cursor Agent", executable: "cursor-agent",
        launchArgs: ["acp"], sku: "cursor-agent",
        containerHomeDirs: [".cursor", ".config/cursor"],
        authEnvVars: ["CURSOR_API_KEY"],
        credentialFile: ".cursor/cli-config.json")

    /// Every ACP agent profile, in display order (Grok first — the original — then the wrapper
    /// agents). The single source of truth `ACPBackend`, `ProviderAvailability`, and
    /// `SessionController` all consult so adding an agent is one entry here plus the enum case.
    public static let all: [ACPAgent] = [grok, opencode, hermes, cursorAgent]

    /// The profile for a backend id, or nil if that backend isn't ACP-based.
    public static func forBackend(_ backend: BackendID) -> ACPAgent? {
        all.first { $0.backend == backend }
    }
}
