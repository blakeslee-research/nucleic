import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@Suite("Workspace model")
struct WorkspaceModelTests {
    @Test("each class maps to the wire class presence publishes")
    func classesMapToWireClasses() {
        #expect(WorkspaceClass.host.environmentClass == nil)
        #expect(WorkspaceClass.sessionContainer.environmentClass == .linuxContainer)
        #expect(WorkspaceClass.controlContainer.environmentClass == .linuxContainer)
        #expect(WorkspaceClass.scratchContainer.environmentClass == .linuxContainer)
        #expect(WorkspaceClass.macOSVM.environmentClass == .macVM)
        #expect(WorkspaceClass.linuxVM.environmentClass == .linuxVM)
        #expect(WorkspaceClass.allCases.filter(\.isContainer).count == 3)
        #expect(WorkspaceClass.allCases.filter(\.isVM) == [.macOSVM, .linuxVM])
        #expect(!WorkspaceClass.host.isContainer && !WorkspaceClass.host.isVM)
    }

    /// The app's `GuestOS` and `HydrangeaGateMode` become typealiases of these (D4, W3). Their raw
    /// values are persisted (VM registry, the gate-mode setting), so they must not drift.
    @Test("raw values the app persists are pinned")
    func persistedRawValuesArePinned() {
        #expect(WorkspaceGuestOS.allCases.map(\.rawValue) == ["macOS", "linux"])
        #expect(WorkspaceGateMode.allCases.map(\.rawValue) == ["off", "observe", "enforce"])
        #expect(WorkspaceGuestOS.macOS.workspaceClass == .macOSVM)
        #expect(WorkspaceGuestOS.linux.workspaceClass == .linuxVM)
    }

    @Test("a workspace id describes itself by class and name")
    func workspaceIDDescription() throws {
        let id = WorkspaceID(name: "box", workspaceClass: .scratchContainer)
        #expect(id.description == "scratchContainer:box")
        let decoded = try JSONDecoder().decode(
            WorkspaceID.self, from: JSONEncoder().encode(id))
        #expect(decoded == id)
    }

    @Test("engine kinds are open strings with the known engines named")
    func engineKinds() {
        let custom: WorkspaceEngineKind = "test.fake"
        #expect(custom.rawValue == "test.fake")
        #expect(WorkspaceEngineKind.linuxCloudHypervisor.rawValue == "linux.cloudHypervisor")
        #expect(WorkspaceEngineKind.linuxHostKernel != WorkspaceEngineKind.linuxCloudHypervisor)
    }

    @Test("a VM spec clamps sizes and defaults its base to the guest OS")
    func vmSpecDefaults() {
        let spec = VMSpec(
            name: "vm", guestOS: .linux, cpus: 0, memoryGiB: -2, diskGiB: 0, idleTimeout: 60,
            guestUser: "agent")
        #expect(spec.cpus == 1)
        #expect(spec.memoryGiB == 1)
        #expect(spec.diskGiB == 1)
        #expect(spec.baseImage == VMBaseImageRef(guestOS: .linux))
        #expect(spec.workspaceClass == .linuxVM)
        #expect(!spec.wantsDisplay)
        let withScreen = VMSpec(
            name: "vm", guestOS: .macOS, cpus: 4, memoryGiB: 8, idleTimeout: 60, guestUser: "agent",
            display: VMDisplay())
        #expect(withScreen.wantsDisplay)
        #expect(withScreen.diskGiB == nil)
    }

    @Test("a workspace spec reports its logical name")
    func workspaceSpecLogicalName() {
        let container = ContainerSpec(
            name: "c1", image: "img", mounts: [], workdir: "/w", env: [:], idleTimeout: 60,
            agentHomeStaging: "/s", agentHomeWritable: "/h")
        let vm = VMSpec(name: "v1", guestOS: .macOS, cpus: 1, memoryGiB: 1, idleTimeout: 1, guestUser: "a")
        #expect(WorkspaceSpec.host.logicalName == nil)
        #expect(WorkspaceSpec.container(container).logicalName == "c1")
        #expect(WorkspaceSpec.vm(vm).logicalName == "v1")
    }

    /// `ContainerSpec` moved from HydrangeaRuntime (W1) and was reshaped in D2: its clamps and copy
    /// helpers keep every field, the relayed sockets, role and extensions included.
    @Test("the container spec keeps its clamps and copies every field")
    func containerSpecMovedVerbatim() {
        var extensions = WorkspaceExtensions()
        extensions[ProbeFlag.self] = true
        let spec = ContainerSpec(
            name: "a", image: "img", mounts: [.init(host: "/r", container: "/r", readOnly: false)],
            workdir: "/r", env: ["A": "1"], idleTimeout: 30, agentHomeStaging: "/stage",
            agentHomeWritable: "/home", cpus: 0, memoryGiB: 0, runAsUID: 501, runAsGID: 20,
            role: .controlContainer,
            relayedSockets: [
                .init(name: WorkspaceGuestContract.controlSocketName, hostPath: "/c.sock"),
                .init(name: WorkspaceGuestContract.proxySocketName, hostPath: "/p.sock"),
            ],
            extensions: extensions)
        #expect(spec.cpus == 1 && spec.memoryGiB == 1)
        #expect(ContainerSpec.defaultCPUs == 4 && ContainerSpec.defaultMemoryGiB == 4)
        #expect(ContainerSpec.hydrangeaosAgentUID == 501)
        #expect(spec.relayedSocket(named: WorkspaceGuestContract.controlSocketName)?.hostPath == "/c.sock")
        #expect(spec.relayedSocket(named: "absent") == nil)

        let renamed = spec.renamed("b")
        #expect(renamed.name == "b")
        #expect(renamed == ContainerSpec(
            name: "b", image: "img", mounts: spec.mounts, workdir: "/r", env: ["A": "1"],
            idleTimeout: 30, agentHomeStaging: "/stage", agentHomeWritable: "/home", cpus: 1,
            memoryGiB: 1, runAsUID: 501, runAsGID: 20, role: .controlContainer,
            relayedSockets: spec.relayedSockets, extensions: extensions))
        #expect(spec.mergingEnvironment(["A": "2", "B": "3"]).env == ["A": "2", "B": "3"])
        #expect(spec.withEnvironment(merging: ["C": "4"]).env == ["A": "1", "C": "4"])
        #expect(spec.mergingEnvironment([:]) == spec)
        #expect(spec.withEnvironment(merging: [:]) == spec)
    }

    @Test("a bare container spec is a session container with no relays and no extensions")
    func containerSpecDefaults() {
        let spec = ContainerSpec(
            name: "c", image: "img", mounts: [], workdir: "/w", env: [:], idleTimeout: 1,
            agentHomeStaging: "/s", agentHomeWritable: "/h")
        #expect(spec.role == .sessionContainer)
        #expect(spec.relayedSockets.isEmpty)
        #expect(spec.extensions.isEmpty)
    }

    @Test("extensions: typed keys, defaults are not stored, equality by value")
    func workspaceExtensions() {
        var bag = WorkspaceExtensions()
        #expect(bag[ProbeFlag.self] == false)
        #expect(bag[ProbeLabel.self] == "none")
        bag[ProbeFlag.self] = true
        bag[ProbeLabel.self] = "x"
        #expect(bag[ProbeFlag.self] && bag[ProbeLabel.self] == "x")
        #expect(bag.count == 2 && bag.contains(ProbeFlag.self))
        #expect(bag == WorkspaceExtensions().setting(ProbeLabel.self, to: "x").setting(ProbeFlag.self, to: true))
        #expect(bag != WorkspaceExtensions().setting(ProbeLabel.self, to: "y").setting(ProbeFlag.self, to: true))
        bag[ProbeFlag.self] = false
        #expect(!bag.contains(ProbeFlag.self) && bag.count == 1)
        bag[ProbeLabel.self] = "none"
        #expect(bag.isEmpty && bag == WorkspaceExtensions())
    }

    @Test("naming classifies a logical container name into its role")
    func namingContainerRole() {
        let naming = WorkspaceNaming(prefix: "acme", channelSuffix: "-dev", nonReleaseSuffixes: ["-dev"])
        #expect(naming.containerRole(ofLogicalName: naming.sharedControl) == .controlContainer)
        #expect(naming.containerRole(ofLogicalName: naming.sharedControl(family: .codex)) == .controlContainer)
        #expect(naming.containerRole(ofLogicalName: "acme-scr-1234abcd-build-dev") == .scratchContainer)
        #expect(naming.containerRole(ofLogicalName: "acme-1234abcd-dev") == .sessionContainer)
    }
}

private enum ProbeFlag: WorkspaceExtensionKey {
    static let defaultValue = false
}

private enum ProbeLabel: WorkspaceExtensionKey {
    static let defaultValue = "none"
}
