import Foundation

/// Provider launch policy for sessions whose subagents must be Nucleic-managed.
///
/// A prompt telling the model not to use its native fan-out is not an enforcement boundary: the
/// provider can still emit a native spawn tool call before Nucleic's approval bridge gets a chance
/// to deny it, which leaves an inert `Task`/`Agent` lifecycle in the transcript. Remove the native
/// tools at process launch instead. The approval-time denial remains as defense in depth for older
/// provider builds that ignore their launch switch.
enum NativeSubagentPolicy {
    /// Orchestra is fail-closed on the mode itself, not on whether its spawner happened to be wired
    /// successfully this turn. Controlled ordinary/worker chats also use the blocking Nucleic
    /// spawner and therefore keep the existing native-tool block.
    static func applies(to run: RunSpec) -> Bool {
        run.orchestraActive || run.blockingSubagentSpawner != nil
    }

    /// Claude Code's current and legacy names for its built-in subagent spawn tool.
    static func claudeLaunchArguments(for run: RunSpec) -> [String] {
        applies(to: run) ? ["--disallowedTools", "Task,Agent"] : []
    }

    /// Codex exposes `spawn_agent`/collaboration tools through these feature gates. Disable both the
    /// stable implementation and its opt-in successor so user config cannot reintroduce either one.
    static func codexLaunchArguments(for run: RunSpec) -> [String] {
        applies(to: run)
            ? ["--disable", "multi_agent", "--disable", "multi_agent_v2"]
            : []
    }

    /// Grok's dedicated launch switch removes its built-in `spawn_subagent` surface.
    static func grokLaunchArguments(for run: RunSpec) -> [String] {
        applies(to: run) ? ["--no-subagents"] : []
    }
}
