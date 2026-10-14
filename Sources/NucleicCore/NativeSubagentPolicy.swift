import Foundation

/// Provider launch spellings for sessions whose subagents must be Nucleic-managed.
///
/// A prompt telling the model not to use its native fan-out is not an enforcement boundary: the
/// provider can still emit a native spawn tool call before Nucleic's approval bridge gets a chance
/// to deny it, which leaves an inert `Task`/`Agent` lifecycle in the transcript. Remove the native
/// tools at process launch instead. The approval-time denial remains as defense in depth for older
/// provider builds that ignore their launch switch.
///
/// Whether a run must lose its native sub-agents is the host's decision, carried by the leased
/// endpoint (``ToolEndpointLease/nativeRolesToBlock``): an Orchestra supervisor is fail-closed on the
/// mode itself, not on whether its spawner happened to be wired this turn, and controlled ordinary or
/// worker chats that use the blocking spawner keep the block too. This type only knows how each
/// provider spells the switch for the roles it is handed.
enum NativeSubagentPolicy {
    /// Claude Code's current and legacy names for its built-in subagent spawn tool.
    static func claudeLaunchArguments(blocking roles: Set<NativeToolRole>) -> [String] {
        roles.contains(.subagentSpawn) ? ["--disallowedTools", "Task,Agent"] : []
    }

    /// Codex exposes `spawn_agent`/collaboration tools through these feature gates. Disable both the
    /// stable implementation and its opt-in successor so user config cannot reintroduce either one.
    static func codexLaunchArguments(blocking roles: Set<NativeToolRole>) -> [String] {
        roles.contains(.subagentSpawn)
            ? ["--disable", "multi_agent", "--disable", "multi_agent_v2"]
            : []
    }

    /// Grok's dedicated launch switch removes its built-in `spawn_subagent` surface.
    static func grokLaunchArguments(blocking roles: Set<NativeToolRole>) -> [String] {
        roles.contains(.subagentSpawn) ? ["--no-subagents"] : []
    }
}
