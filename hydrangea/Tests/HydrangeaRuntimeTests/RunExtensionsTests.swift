import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import Testing

private enum FlagKey: RunExtensionKey {
    static let defaultValue = false
}

private enum LabelKey: RunExtensionKey {
    static let defaultValue = "unset"
}

/// Shaped like the host callbacks the bag exists to carry: optional, main-actor, async.
private typealias Callback = @MainActor @Sendable (Int) async -> Int

private enum CallbackKey: RunExtensionKey {
    static let defaultValue: Callback? = nil
}

/// Two keys with the same value type must still be independent slots.
private enum OtherFlagKey: RunExtensionKey {
    static let defaultValue = false
}

@Suite struct RunExtensionsTests {
    @Test func unsetKeysReadTheirDefault() {
        let bag = RunExtensions()
        #expect(bag[FlagKey.self] == false)
        #expect(bag[LabelKey.self] == "unset")
        #expect(bag[CallbackKey.self] == nil)
        #expect(bag.isEmpty)
        #expect(!bag.contains(FlagKey.self))
    }

    @Test func setThenGetRoundTrips() {
        var bag = RunExtensions()
        bag[FlagKey.self] = true
        bag[LabelKey.self] = "hello"
        #expect(bag[FlagKey.self])
        #expect(bag[LabelKey.self] == "hello")
        #expect(bag.count == 2)
        #expect(bag.contains(FlagKey.self))
    }

    @Test func keysWithTheSameValueTypeAreIndependent() {
        var bag = RunExtensions()
        bag[FlagKey.self] = true
        #expect(bag[OtherFlagKey.self] == false)
        #expect(!bag.contains(OtherFlagKey.self))
    }

    @Test func copiesDoNotShareStorage() {
        var original = RunExtensions()
        original[LabelKey.self] = "a"
        var copy = original
        copy[LabelKey.self] = "b"
        #expect(original[LabelKey.self] == "a")
        #expect(copy[LabelKey.self] == "b")
    }

    @Test func settingTheDefaultExplicitlyStillCounts() {
        var bag = RunExtensions()
        bag[CallbackKey.self] = nil
        #expect(bag.contains(CallbackKey.self))
        #expect(bag[CallbackKey.self] == nil)
    }

    /// The bag's reason to exist: a main-actor async closure survives the type-erased round trip
    /// and is still callable.
    @Test @MainActor func isolatedAsyncClosuresSurviveTheRoundTrip() async {
        var bag = RunExtensions()
        bag[CallbackKey.self] = { @MainActor value in value * 2 }
        let callback = bag[CallbackKey.self]
        #expect(callback != nil)
        #expect(await callback?(21) == 42)
    }

    @Test func specsCarryAndCopyTheirExtensions() {
        var bag = RunExtensions()
        bag[LabelKey.self] = "run"
        let run = RunSpec(
            sessionID: SessionID(rawValue: "s"), worktree: "/wt", prompt: AgentInput(text: "x"),
            extensions: bag)
        var copy = run
        copy.extensions[LabelKey.self] = "changed"
        #expect(run.extensions[LabelKey.self] == "run")
        #expect(copy.extensions[LabelKey.self] == "changed")

        let resume = ResumeSpec(
            sessionID: SessionID(rawValue: "s"), backendSessionID: "native", worktree: "/wt",
            extensions: run.extensions)
        #expect(resume.extensions[LabelKey.self] == "run")
        #expect(resume.prompt == nil)
        #expect(resume.fork == false)
    }
}

@Suite struct RunSpecDefaultsTests {
    @Test func providerNeutralFieldsDefaultOff() {
        let run = RunSpec(
            sessionID: SessionID(rawValue: "s"), worktree: "/wt", prompt: AgentInput(text: "x"),
            extensions: RunExtensions())
        #expect(run.model == nil)
        #expect(run.effort == nil)
        #expect(!run.autoApprove)
        #expect(run.sandbox == nil)
        #expect(run.container == nil)
        #expect(!run.allowHostExec)
        #expect(!run.allowMacVMExec)
        #expect(!run.allowMacVMComputer)
        #expect(!run.allowLinuxVMExec)
        #expect(!run.allowLinuxVMComputer)
        #expect(!run.allowAgentContainers)
        #expect(run.vmShareRoots.isEmpty)
        #expect(run.appendSystemPrompt == nil)
        #expect(run.extraEnv.isEmpty)
        #expect(run.extraArgs.isEmpty)
        #expect(run.extensions.isEmpty)
        guard case .interactive = run.approvalPolicy else {
            Issue.record("default approval policy should be interactive")
            return
        }
    }
}

@Suite struct ContainerSpecRuntimeTests {
    private func spec(cpus: Int = ContainerSpec.defaultCPUs) -> ContainerSpec {
        ContainerSpec(
            name: "c", image: "img", mounts: [.init(host: "/a", container: "/a", readOnly: true)],
            workdir: "/a", env: ["K": "1"], idleTimeout: 60, claudeHomeStaging: "/s",
            claudeHomeWritable: "/w", cpus: cpus)
    }

    @Test func sdkResourceDefaults() {
        #expect(ContainerSpec.defaultCPUs == 4)
        #expect(ContainerSpec.defaultMemoryGiB == 4)
        let s = spec()
        #expect(s.cpus == 4)
        #expect(s.memoryGiB == 4)
    }

    @Test func resourcesClampToAtLeastOne() {
        #expect(spec(cpus: 0).cpus == 1)
    }

    @Test func copiesPreserveEverythingButWhatTheyChange() {
        let base = spec()
        let merged = base.mergingEnvironment(["K": "2", "J": "3"])
        #expect(merged.env == ["K": "2", "J": "3"])
        #expect(merged.name == base.name && merged.mounts == base.mounts)
        let renamed = base.renamed("physical")
        #expect(renamed.name == "physical")
        #expect(renamed.env == base.env)
        let withEnv = base.withEnvironment(merging: ["J": "4"])
        #expect(withEnv.env == ["K": "1", "J": "4"])
        #expect(withEnv == base.mergingEnvironment(["J": "4"]))
    }
}
