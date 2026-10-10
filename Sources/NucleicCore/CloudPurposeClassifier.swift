import Foundation
import HydrangeaProtocol

// The purpose classifier's opt-in **cloud lane** (Settings → Agents → Intelligence). Everything
// else in the classifier stack is local by construction — keyword heuristics, the bundled Core ML
// model, Apple Foundation Models. This is the one layer that sends the head of a draft prompt to a
// provider, so it is off unless the user turns it on, and it only ever runs on a provider they are
// already signed in to for chats.

/// What the user chose in Settings for cloud purpose classification. Off by default: this is the
/// only classifier layer that leaves the machine, so it must be a deliberate choice rather than
/// something a missing default can switch on.
public enum CloudPurposeClassifierMode: String, CaseIterable, Sendable, Identifiable {
    case off
    case automatic
    /// Pin the GPT lane (`gpt-6-luna`).
    case luna
    /// Pin the Claude lane (`claude-haiku-5-5`). The raw value names the family rather than a
    /// version, so a stored choice survives the next Haiku bump.
    case haiku

    public static let storageKey = "nucleic.intelligenceCloudClassifier"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .off: return "Off"
        case .automatic: return "Automatic (prefers Haiku 5.5)"
        case .luna: return "GPT-6 Luna"
        case .haiku: return "Haiku 5.5"
        }
    }

    /// The stored choice. An unset or unrecognized value is `.off` — see the type comment.
    public static var current: CloudPurposeClassifierMode {
        guard let raw = UserDefaults.standard.string(forKey: storageKey) else { return .off }
        return CloudPurposeClassifierMode(rawValue: raw) ?? .off
    }

    /// The SKU this mode classifies on right now, or nil when the lane shouldn't run at all.
    ///
    /// Haiku 5.5 is the default preference: it costs the same as Luna per token and answers a
    /// one-shot label without Luna's need to run at its top reasoning rung. A *pinned* choice still
    /// yields to the other lane when its provider isn't connected — the alternative is silently
    /// classifying nothing, which reads to the user as the setting having no effect.
    public func resolvedModel(connected: Set<BackendID>) -> CloudPurposeModel? {
        func reachable(_ model: CloudPurposeModel) -> Bool {
            connected.contains(where: { model.backend.matchesLane(of: $0) })
        }
        switch self {
        case .off:
            return nil
        case .automatic, .haiku:
            if reachable(.haiku) { return .haiku }
            return reachable(.luna) ? .luna : nil
        case .luna:
            if reachable(.luna) { return .luna }
            return reachable(.haiku) ? .haiku : nil
        }
    }
}

extension BackendID {
    /// Whether `other` reaches this backend's provider lane — `codexExec` and `codex` are the
    /// same OpenAI account, exactly as `IntelligenceRouter` treats them when routing chats.
    fileprivate func matchesLane(of other: BackendID) -> Bool {
        func lane(_ backend: BackendID) -> BackendID { backend == .codexExec ? .codex : backend }
        return lane(self) == lane(other)
    }
}

/// One cloud SKU the classifier can run on, plus the CLI that reaches it. Both are small,
/// bottom-cost-tier models (`IntelligenceRouter.costTier` 0): an 8-way label over 600 characters
/// is not work that rewards a larger model, and this runs on every settled draft.
public struct CloudPurposeModel: Sendable, Equatable {
    public let sku: String
    public let backend: BackendID
    public let executable: String
    /// The model argument the CLI itself takes. Both lanes pass the full SKU: Claude Code's
    /// `haiku` alias resolves to whichever Haiku the installed CLI knows, and the agent images
    /// install it `@latest` at build time, so an older image would quietly answer on Haiku 4.5.
    public let cliModel: String

    public static let luna = CloudPurposeModel(
        sku: "gpt-6-luna", backend: .codex, executable: "codex", cliModel: "gpt-6-luna")
    public static let haiku = CloudPurposeModel(
        sku: "claude-haiku-5-5", backend: .claudeCode, executable: "claude",
        cliModel: "claude-haiku-5-5")
}

/// The seam the layered classifier consumes, so tests can stand in for the cloud lane without
/// spawning a CLI.
public protocol CloudPurposeClassifying: Sendable {
    var model: CloudPurposeModel { get }
    /// The cloud verdict, or nil when the lane couldn't serve (CLI missing, not signed in, no
    /// network, deadline, garbled answer). Nil is not "general" — the caller falls back through
    /// the local layers instead.
    func classify(prompt: String) async -> PurposeVerdict?
    /// The same verdict over an *agent's* reply prose, for Context Switch's turn-end watcher
    /// (CONTEXT_SWITCH §3.2). A separate method rather than a flag because it renders a
    /// differently framed template — reply prose asked with the request-shaped prompt is the
    /// domain mismatch this lane exists to avoid. `prose` arrives bounded and tail-biased from
    /// `HeuristicSummary.contextSwitchReplyProse`; it is passed whole, never re-truncated.
    func classifyReply(prose: String) async -> PurposeVerdict?
}

/// Runs one classification as a single non-interactive turn on a small cloud SKU.
///
/// Both lanes go through `DelegatedIntelligenceProvider`, which renders the *same* prompt templates
/// the mesh and AFM layers use (`IntelligenceDelegate.classifyPromptPurpose` for a draft,
/// `.classifyReplyPurpose` for an agent's reply) — so switching lanes changes which model answers,
/// never what it was asked.
public struct CloudPurposeClassifier: CloudPurposeClassifying {
    public let model: CloudPurposeModel
    private let provider: DelegatedIntelligenceProvider

    /// One provider per lane, process-wide. Each carries a one-slot `AFMRequestQueue`, which is
    /// what keeps a burst of debounce ticks from forking a pile of CLI processes — a per-call
    /// provider would hand every tick its own empty queue and lose exactly that.
    private static let lunaProvider = DelegatedIntelligenceProvider(
        backend: CodexCLIIntelligenceBackend(
            executable: CloudPurposeModel.luna.executable, model: CloudPurposeModel.luna.cliModel))
    private static let haikuProvider = DelegatedIntelligenceProvider(
        backend: AgentCLIIntelligenceBackend(
            executable: CloudPurposeModel.haiku.executable,
            model: CloudPurposeModel.haiku.cliModel))

    public init(model: CloudPurposeModel) {
        self.model = model
        self.provider = model.backend == .codex ? Self.lunaProvider : Self.haikuProvider
    }

    /// The classifier for the current Settings choice, or nil when the lane is off or no
    /// provider that could serve it is connected.
    public static func resolved(
        mode: CloudPurposeClassifierMode = .current, connected: Set<BackendID>
    ) -> CloudPurposeClassifier? {
        mode.resolvedModel(connected: connected).map(CloudPurposeClassifier.init(model:))
    }

    public func classify(prompt: String) async -> PurposeVerdict? {
        await provider.cloudClassifyPromptPurpose(prompt: prompt, sku: model.sku)
    }

    public func classifyReply(prose: String) async -> PurposeVerdict? {
        await provider.cloudClassifyReplyPurpose(reply: prose, sku: model.sku)
    }
}
