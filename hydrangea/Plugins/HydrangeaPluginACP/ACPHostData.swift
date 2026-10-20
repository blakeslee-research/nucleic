import Foundation
import HydrangeaProtocol
import HydrangeaRuntime

/// What only the ACP backend needs from its host, as data (A2 P11b). Everything else it reaches
/// through `AgentBackendHost`; the default is a host with no resume mapping of its own.
public struct ACPHostData: Sendable {
    /// The run a resumed turn runs as (each ACP turn starts a fresh provider process, so every
    /// capability is rebuilt).
    public var resumeRun: @Sendable (ResumeSpec) -> RunSpec

    public init(
        resumeRun: @escaping @Sendable (ResumeSpec) -> RunSpec = { ACPHostData.plainResumeRun($0) }
    ) {
        self.resumeRun = resumeRun
    }

    /// A resumed turn as the plain resume: its fields, an empty prompt when it has none, and its
    /// extensions unchanged.
    public static func plainResumeRun(_ resume: ResumeSpec) -> RunSpec {
        RunSpec(
            sessionID: resume.sessionID, worktree: resume.worktree,
            prompt: resume.prompt ?? AgentInput(parts: []), model: resume.model,
            effort: resume.effort, autoApprove: resume.autoApprove, container: resume.container,
            allowHostExec: resume.allowHostExec, allowMacVMExec: resume.allowMacVMExec,
            allowMacVMComputer: resume.allowMacVMComputer, allowLinuxVMExec: resume.allowLinuxVMExec,
            allowLinuxVMComputer: resume.allowLinuxVMComputer,
            allowAgentContainers: resume.allowAgentContainers, vmShareRoots: resume.vmShareRoots,
            appendSystemPrompt: resume.appendSystemPrompt, extensions: resume.extensions)
    }
}
