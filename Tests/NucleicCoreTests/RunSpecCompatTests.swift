import Foundation
import HydrangeaContinuity
import Testing

@testable import NucleicCore

/// `RunSpec`/`ResumeSpec` moved into the SDK (`HydrangeaRuntime`) and their Nucleic-only fields into
/// a typed extension bag (`Runtime/NucleicRunExtensions.swift`). These pin that the move changed
/// nothing a backend can observe: every legacy label still lands on its legacy accessor, and each
/// backend's `runSpec(resuming:)` helper still carries exactly the fields it carried before. A key
/// forgotten in one of those helpers silently drops a tool, which is the regression the bag makes
/// easy and these exist to catch.
@Suite("RunSpec compat over the runtime extension bag")
struct RunSpecCompatTests {
    /// Every product field, in declaration order. Adding a key to `NucleicRunExtensions.swift`
    /// without adding it here fails `everyLegacyLabelRoundTrips` on the count.
    enum Field: CaseIterable {
        case orchestraActive, orchestraWorkerSpawner, blockingWorkerSpawner, orchestraPlanHandler
        case orchestraSuperviseHandler, orchestraReplyToWorkerHandler
        case orchestraArchiveSubsessionHandler, orchestraUpdateWorkerHandler
        case orchestraAskSupervisorHandler, meshMessaging, knowledge, obsidian, obsidianEvents
        case pullRequestReview, monitorEventSink, mcp

        func isSet(in bag: RunExtensions) -> Bool {
            switch self {
            case .orchestraActive: bag.contains(OrchestraActiveKey.self)
            case .orchestraWorkerSpawner: bag.contains(OrchestraWorkerSpawnerKey.self)
            case .blockingWorkerSpawner: bag.contains(BlockingWorkerSpawnerKey.self)
            case .orchestraPlanHandler: bag.contains(OrchestraPlanHandlerKey.self)
            case .orchestraSuperviseHandler: bag.contains(OrchestraSuperviseHandlerKey.self)
            case .orchestraReplyToWorkerHandler: bag.contains(OrchestraReplyToWorkerHandlerKey.self)
            case .orchestraArchiveSubsessionHandler:
                bag.contains(OrchestraArchiveSubsessionHandlerKey.self)
            case .orchestraUpdateWorkerHandler: bag.contains(OrchestraUpdateWorkerHandlerKey.self)
            case .orchestraAskSupervisorHandler: bag.contains(OrchestraAskSupervisorHandlerKey.self)
            case .meshMessaging: bag.contains(MeshMessagingKey.self)
            case .knowledge: bag.contains(KnowledgeToolsKey.self)
            case .obsidian: bag.contains(ObsidianToolsKey.self)
            case .obsidianEvents: bag.contains(ObsidianEventsKey.self)
            case .pullRequestReview: bag.contains(PullRequestReviewKey.self)
            case .monitorEventSink: bag.contains(MonitorEventSinkKey.self)
            case .mcp: bag.contains(MCPLaunchKey.self)
            }
        }
    }

    static let launch = MCPLaunchSpec(projectID: UUID(uuidString: "00000000-0000-0000-0000-0000000000A1"))

    static let knowledge = KnowledgeToolHandlers(
        search: { _ in .denied(message: "search") }, get: { _ in .denied(message: "get") },
        add: { _ in .denied(message: "add") }, edit: { _ in .denied(message: "edit") })

    static let obsidian = ObsidianToolHandlers(
        status: { _ in .denied(message: "obsidian") },
        list: { _ in .result(.array([])) }, read: { _ in .result(.object([:])) },
        search: { _ in .result(.array([])) }, graph: { _ in .result(.object([:])) },
        watch: { _ in .result(.object([:])) }, write: { _ in .ran(.object([:])) },
        patch: { _ in .ran(.object([:])) }, move: { _ in .ran(.object([:])) },
        delete: { _ in .ran(.object([:])) }, open: { _ in .ran(.object([:])) },
        command: { _ in .ran(.object([:])) }, plugins: { _ in .ran(.object([:])) })

    static let mesh = MeshMessagingHandlers(
        send: { _ in "sent" }, subscribe: { _ in "subscribed" }, waitForMessage: { _, _ in "waited" })

    /// A `ResumeSpec` with every product field set, each closure answering with its own marker.
    static func fullResume() -> ResumeSpec {
        ResumeSpec(
            sessionID: SessionID(rawValue: "compat"), backendSessionID: "native-1", worktree: "/wt",
            prompt: AgentInput(text: "again"), model: "m", effort: "high", autoApprove: true,
            fork: true, allowHostExec: true, allowMacVMExec: true, allowMacVMComputer: true,
            allowLinuxVMExec: true, allowLinuxVMComputer: true, allowAgentContainers: true,
            vmShareRoots: ["/repo"],
            orchestraActive: true,
            orchestraWorkerSpawner: { _ in .denied(message: "spawner") },
            blockingWorkerSpawner: { _ in .denied(message: "blocking") },
            orchestraPlanHandler: { _ in .denied(message: "plan") },
            orchestraSuperviseHandler: { batch in
                OrchestraSuperviseResult(events: [], remainingRunning: 7, awaitedBatch: batch)
            },
            orchestraReplyToWorkerHandler: { _ in .unknown(message: "reply") },
            orchestraArchiveSubsessionHandler: { _ in .denied(message: "archive") },
            orchestraUpdateWorkerHandler: { _ in .denied(message: "update") },
            orchestraAskSupervisorHandler: { _ in .answered("ask") },
            meshMessaging: mesh, knowledge: knowledge, obsidian: obsidian,
            obsidianEvents: { _, _ in }, pullRequestReview: PullRequestReviewHandlers { _ in "pr" },
            monitorEventSink: { _, _ in }, mcp: launch, appendSystemPrompt: "guidance")
    }

    @Test @MainActor func everyLegacyLabelRoundTrips() async {
        let resume = Self.fullResume()
        #expect(resume.extensions.count == Field.allCases.count)
        for field in Field.allCases { #expect(field.isSet(in: resume.extensions), "\(field)") }

        #expect(resume.orchestraActive)
        #expect(await resume.orchestraWorkerSpawner?(Self.request) == .denied(message: "spawner"))
        #expect(await resume.blockingWorkerSpawner?(Self.request) == .denied(message: "blocking"))
        #expect(await resume.orchestraSuperviseHandler?("b").remainingRunning == 7)
        #expect(await resume.orchestraAskSupervisorHandler?("q") == .answered("ask"))
        #expect(await resume.meshMessaging?.subscribe("t") == "subscribed")
        #expect(await resume.pullRequestReview?.submit(Self.review) == "pr")
        #expect(resume.knowledge != nil)
        #expect(resume.obsidian != nil)
        #expect(resume.obsidianEvents != nil)
        #expect(resume.monitorEventSink != nil)
        #expect(resume.mcp == Self.launch)
        #expect(resume.orchestraPlanHandler != nil)
        #expect(resume.orchestraReplyToWorkerHandler != nil)
        #expect(resume.orchestraArchiveSubsessionHandler != nil)
        #expect(resume.orchestraUpdateWorkerHandler != nil)
        // Provider-neutral fields stay first-class on the SDK spec.
        #expect(resume.backendSessionID == "native-1")
        #expect(resume.fork)
        #expect(resume.vmShareRoots == ["/repo"])
        #expect(resume.appendSystemPrompt == "guidance")
    }

    @Test func legacyInitWithNoProductFieldsLeavesTheBagEmpty() {
        let run = RunSpec(sessionID: SessionID(rawValue: "s"), worktree: "/wt", prompt: AgentInput(parts: []))
        #expect(run.extensions.isEmpty)
        #expect(!run.orchestraActive)
        #expect(run.orchestraWorkerSpawner == nil)
        #expect(run.knowledge == nil)
        #expect(run.mcp == nil)
        let resume = ResumeSpec(sessionID: SessionID(rawValue: "s"), backendSessionID: "n", worktree: "/wt")
        #expect(resume.extensions.isEmpty)
    }

    @Test func runSpecLegacyLabelsLandInTheBag() {
        let run = RunSpec(
            sessionID: SessionID(rawValue: "s"), worktree: "/wt", prompt: AgentInput(parts: []),
            knowledge: Self.knowledge, mcp: Self.launch, extraEnv: ["A": "1"], extraArgs: ["--x"])
        #expect(run.extensions.count == 2)
        #expect(run.knowledge != nil)
        #expect(run.mcp == Self.launch)
        #expect(run.extraEnv == ["A": "1"])
        #expect(run.extraArgs == ["--x"])
    }

    /// `isUnattendedOrchestraRun` reads the same two signals it did as a stored-field property.
    @Test func unattendedParity() {
        func run(active: Bool, ask: Bool, blocking: Bool) -> RunSpec {
            let spawner: OrchestraWorkerSpawner = { _ in .denied(message: "x") }
            let askHandler: OrchestraAskSupervisorHandler = { _ in .answered("x") }
            return RunSpec(
                sessionID: SessionID(rawValue: "s"), worktree: "/wt", prompt: AgentInput(parts: []),
                orchestraActive: active,
                blockingWorkerSpawner: blocking ? spawner : nil,
                orchestraAskSupervisorHandler: ask ? askHandler : nil)
        }
        for active in [false, true] {
            for ask in [false, true] {
                for blocking in [false, true] {
                    #expect(
                        run(active: active, ask: ask, blocking: blocking).isUnattendedOrchestraRun
                            == (active || ask))
                }
            }
        }
        #expect(Self.fullResume().isUnattendedOrchestraRun)
    }

    // MARK: - Resume helpers carry what they carried before the move

    static let codexAndACPFields: Set<Field> = [
        .orchestraActive, .orchestraWorkerSpawner, .blockingWorkerSpawner, .orchestraPlanHandler,
        .orchestraSuperviseHandler, .orchestraReplyToWorkerHandler,
        .orchestraArchiveSubsessionHandler, .orchestraUpdateWorkerHandler,
        .orchestraAskSupervisorHandler, .meshMessaging, .mcp,
    ]

    private func carried(_ run: RunSpec) -> Set<Field> {
        Set(Field.allCases.filter { $0.isSet(in: run.extensions) })
    }

    private func expectNeutralFieldsCarried(_ run: RunSpec) {
        #expect(run.sessionID.rawValue == "compat")
        #expect(run.worktree == "/wt")
        #expect(run.prompt == AgentInput(text: "again"))
        #expect(run.model == "m" && run.effort == "high" && run.autoApprove)
        #expect(run.allowHostExec && run.allowMacVMExec && run.allowMacVMComputer)
        #expect(run.allowLinuxVMExec && run.allowLinuxVMComputer && run.allowAgentContainers)
        #expect(run.vmShareRoots == ["/repo"])
        #expect(run.appendSystemPrompt == "guidance")
    }

    @Test func claudeResumeCarriesEveryField() {
        let run = ClaudeCodeBackend.runSpec(forResume: Self.fullResume())
        #expect(carried(run) == Set(Field.allCases))
        expectNeutralFieldsCarried(run)
    }

    @Test func codexAppServerResumeCarriesItsFields() {
        let run = CodexAppServerBackend.runSpec(resuming: Self.fullResume())
        #expect(carried(run) == Self.codexAndACPFields)
        expectNeutralFieldsCarried(run)
    }

    @Test func codexExecResumeCarriesItsFields() {
        let run = CodexExecBackend.runSpec(resuming: Self.fullResume())
        #expect(carried(run) == Self.codexAndACPFields)
        expectNeutralFieldsCarried(run)
    }

    @Test func acpResumeCarriesItsFields() {
        let run = ACPBackend.runSpec(resuming: Self.fullResume())
        #expect(carried(run) == Self.codexAndACPFields)
        expectNeutralFieldsCarried(run)
    }

    @Test func grokBuildResumeAlsoCarriesTheMonitorSink() {
        let run = GrokBuildBackend.runSpec(resuming: Self.fullResume())
        #expect(carried(run) == Self.codexAndACPFields.union([.monitorEventSink]))
        expectNeutralFieldsCarried(run)
    }

    // MARK: - Fixtures

    static let request = OrchestraWorkerRequest(task: "t", prompt: "p")
    static let review = PullRequestReview(summary: "s", verdict: .comment)
}

/// The SDK owns `ContainerSpec`'s resource defaults now; the app's settings defaults (what a
/// session gets when the user never touched the sliders) must stay equal to them.
@Suite("ContainerSpec SDK defaults")
struct ContainerSpecDefaultsTests {
    @Test func sdkDefaultsMatchContainerServiceSettings() {
        #expect(ContainerSpec.defaultCPUs == ContainerServiceSettings.defaultContainerCPUs)
        #expect(ContainerSpec.defaultMemoryGiB == ContainerServiceSettings.defaultContainerMemoryGiB)
    }
}
