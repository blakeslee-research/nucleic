import Foundation

// MARK: - Process launch contract (ADAPTERS §0.1)

// `StdinMode` lives in HydrangeaWorkspaces (C1 W1), re-exported by this module.

public struct ProcessSpec: Sendable {
    public let executable: String
    public let args: [String]
    public let cwd: String
    public let env: [String: String]
    public let stdinMode: StdinMode
    /// Keys to strip from the *inherited* host environment before the child launches. A launched
    /// child normally inherits the host process's own environment; this lets a caller guarantee a
    /// credential the host happened to inherit (e.g. an ambient `ANTHROPIC_API_KEY`) never reaches a
    /// subprocess. `env` still wins over the inherited value; removal applies after that merge.
    public let removeFromEnvironment: Set<String>

    public init(
        executable: String, args: [String], cwd: String,
        env: [String: String] = [:], stdinMode: StdinMode = .pipe,
        removeFromEnvironment: Set<String> = []
    ) {
        self.executable = executable
        self.args = args
        self.cwd = cwd
        self.env = env
        self.stdinMode = stdinMode
        self.removeFromEnvironment = removeFromEnvironment
    }
}
