import Foundation

/// How much of the machine a backend's agent may touch (the Codex-style sandbox levels). Lives in
/// the protocol leaf rather than `HydrangeaRuntime` because the step checkpoint's resume context
/// names it, and that checkpoint travels on the transfer wire
/// (hydrangea/docs/HYDRANGEA_RUNTIME_PORT.md §4.3). The raw values are its encoding; do not
/// change them.
public enum SandboxMode: String, Sendable, Codable {
    case readOnly = "read-only"
    case workspaceWrite = "workspace-write"
    case fullAccess = "danger-full-access"
}
