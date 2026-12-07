import Foundation
import HydrangeaProtocol

/// How a host names its workspaces (C1 plan §1.8). It replaces the product-named statics the app's
/// container and VM managers carry. Every name is derived from a host-supplied `prefix` and a build
/// `channelSuffix`, so an embedding app's value reproduces its existing names byte for byte; the
/// launch-time disk GC therefore still recognizes and keeps every existing container. A daemon uses
/// its own prefix and starts with a fresh store.
public struct WorkspaceNaming: Sendable, Equatable {
    /// The head of every name (no trailing hyphen).
    public let prefix: String
    /// This build channel's tag, appended to every name ("" for a release build, "-beta", ...).
    public let channelSuffix: String
    /// Every non-empty suffix any build of this host can carry, so a release build can tell other
    /// channels' names apart from its own untagged ones.
    public let nonReleaseSuffixes: [String]

    public init(prefix: String, channelSuffix: String, nonReleaseSuffixes: [String]) {
        self.prefix = prefix
        self.channelSuffix = channelSuffix
        self.nonReleaseSuffixes = nonReleaseSuffixes
    }

    /// The per-family shared control containers, used when a host splits them by backend so agents
    /// of different families never share a sandbox.
    public enum ControlFamily: String, Sendable, CaseIterable {
        case claude, codex, xai, opencode, openclaw, hermes, cursor, google

        /// The family a backend's sessions share a control container with; `nil` for a backend
        /// that always uses the primary shared container.
        public init?(backend: BackendID) {
            switch backend {
            case .claudeCode: self = .claude
            case .codex, .codexExec: self = .codex
            case .grok: self = .xai
            case .opencode: self = .opencode
            case .openclaw: self = .openclaw
            case .hermes: self = .hermes
            case .cursorAgent: self = .cursor
            case .antigravity: self = .google
            case .acp: return nil
            }
        }
    }

    /// Whether a container or clone name belongs to this build channel. The on-disk store is shared
    /// across installed builds, so disk GC reaps only names this predicate accepts: a non-release
    /// build owns names ending in its suffix; a release build owns names carrying no non-release tag.
    public func owns(_ name: String) -> Bool {
        channelSuffix.isEmpty
            ? !nonReleaseSuffixes.contains(where: name.hasSuffix)
            : name.hasSuffix(channelSuffix)
    }

    /// A session's own container: `<prefix>-<short>` plus the channel suffix, lowercased because
    /// session ids are uppercase while container names (and the reconcile parser) are lowercase.
    public func sessionContainer(for session: SessionID) -> String {
        "\(prefix)-\(session.short.lowercased())\(channelSuffix)"
    }

    /// The head every scratch box's logical name carries, whatever its session.
    public var scratchNamePrefix: String { "\(prefix)-scr-" }

    /// The logical-name prefix of one session's scratch boxes. The channel suffix rides on the end of
    /// the composed name, so it is not here.
    public func scratchPrefix(for session: SessionID) -> String {
        "\(scratchNamePrefix)\(session.short.lowercased())-"
    }

    /// The primary shared control container (deliberately not of the session-container shape, so
    /// the reconcile parser never mistakes it for one).
    public var sharedControl: String { "\(prefix)-control\(channelSuffix)" }

    /// A family's shared control container.
    public func sharedControl(family: ControlFamily) -> String {
        "\(prefix)-control-\(family.rawValue)\(channelSuffix)"
    }

    /// The shared control container a backend's sessions use, given whether the host splits them.
    public func sharedControl(for backend: BackendID, split: Bool) -> String {
        guard split, let family = ControlFamily(backend: backend) else { return sharedControl }
        return sharedControl(family: family)
    }

    /// Every shared control container name that can exist, primary first, for lifecycle sweeps that
    /// must stay correct whatever the split setting is now.
    public var allSharedControls: [String] {
        [sharedControl] + ControlFamily.allCases.map { sharedControl(family: $0) }
    }

    /// The logical control names that run under a randomized physical name: the per-family ones.
    /// The primary is excluded: when splitting is off it has no sibling for an agent to target.
    public var randomizedControls: Set<String> {
        Set(ControlFamily.allCases.map { sharedControl(family: $0) })
    }

    /// The physical name of a randomized control container. The family is deliberately not encoded,
    /// and the channel tag stays last so ``owns(_:)`` still scopes it.
    public func physicalControl(word: String) -> String {
        "\(prefix)-control-\(word)\(channelSuffix)"
    }

    /// The container class a logical name of this naming denotes: a shared control container, an
    /// agent's scratch box, or (any other name) a session's own container.
    public func containerRole(ofLogicalName name: String) -> WorkspaceClass {
        if allSharedControls.contains(name) { return .controlContainer }
        if name.hasPrefix(scratchNamePrefix) { return .scratchContainer }
        return .sessionContainer
    }

    /// A session's VM: `<prefix>-mac-<short>` or `<prefix>-lin-<short>`, plus the channel suffix.
    /// Distinct heads so a session's macOS and Linux clones never collide on the clone store.
    public func vm(for session: SessionID, os: WorkspaceGuestOS) -> String {
        let head: String
        switch os {
        case .macOS: head = "mac"
        case .linux: head = "lin"
        }
        return "\(prefix)-\(head)-\(session.short.lowercased())\(channelSuffix)"
    }
}
