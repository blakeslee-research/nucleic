import Foundation

/// Who started a call of the app's hardened git: the user (a push, a commit, a chat turn's own git, a button) or the app
/// itself in the background (a timer, a launch-time pass). The hardening's rules and reasons do not look at it: a
/// refused call is refused either way. Only who is TOLD differs: a background refusal is logged and kept in the list of
/// recent git notices (`HostGitNoticeHistory`), and is not shown as a red bubble over whatever the user is doing.
///
/// A task-local: it reaches the runner through every `await` of the wrapped work and through child tasks (`async let`,
/// task groups, `Task {}`). It does NOT cross `Task.detached`, a `DispatchQueue` or a `Thread`: a wrapped entry point
/// that hops that way carries it across with `HostGitCallOrigin.current` and `carrying` on the other side.
enum HostGitCallOrigin: String, Sendable, Equatable {
    /// Something the user asked for (the default).
    case user
    /// A call nobody asked for: a timer, a launch-time pass.
    case background

    @TaskLocal static var current: HostGitCallOrigin = .user

    /// Runs `work` with every hardened git call in it marked as a background call.
    @discardableResult
    nonisolated(nonsending) static func background<T>(
        _ work: nonisolated(nonsending) () async throws -> T
    ) async rethrows -> T {
        try await $current.withValue(.background, operation: work)
    }

    /// The synchronous form, for a pass that has no `await` (the origin is read where the call is made).
    @discardableResult
    static func backgroundSync<T>(_ work: () throws -> T) rethrows -> T {
        try $current.withValue(.background, operation: work)
    }

    /// Hands the origin of the calling task to a detached task: capture it before the hop, wrap the detached body with it.
    ///
    ///     let origin = HostGitCallOrigin.current
    ///     Task.detached { await HostGitCallOrigin.carrying(origin) { … } }
    @discardableResult
    nonisolated(nonsending) static func carrying<T>(
        _ origin: HostGitCallOrigin, _ work: nonisolated(nonsending) () async throws -> T
    ) async rethrows -> T {
        try await $current.withValue(origin, operation: work)
    }
}
