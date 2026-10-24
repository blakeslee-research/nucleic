import Foundation
import HydrangeaNode
import HydrangeaWorkspaceRuntime
import HydrangeaWorkspaces
import Testing

@testable import NucleicCore

/// The app's half of C5 §8.20: the per-class lease settings and what they allow, the VM tools
/// routed through the same leased router as `linux_container exec`, and the Mesh Viewer's rows.
@Suite("Workspace leases: settings, VM routing, viewer rows")
struct LeaseSettingsAndRoutingTests {
    private func defaults() -> UserDefaults {
        let name = "lease-settings-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        suite.removePersistentDomain(forName: name)
        return suite
    }

    // MARK: Settings

    @Test("lending and borrowing are off for every class until turned on")
    func defaultsAreOff() {
        let defaults = defaults()
        for kind in WorkspaceClass.allCases {
            #expect(!WorkspaceLeaseSettings.serves(kind, in: defaults))
            #expect(!WorkspaceLeaseSettings.borrows(kind, in: defaults))
        }
        #expect(WorkspaceLeaseSettings.servePolicy(in: defaults).leasable.isEmpty)
        #expect(WorkspaceLeaseSettings.borrowPolicy(in: defaults).classes.isEmpty)
    }

    @Test("each class is switched on its own, and the host never is")
    func perClass() {
        let defaults = defaults()
        WorkspaceLeaseSettings.setServes(true, .linuxVM, in: defaults)
        WorkspaceLeaseSettings.setBorrows(true, .scratchContainer, in: defaults)
        WorkspaceLeaseSettings.setServes(true, .host, in: defaults)
        WorkspaceLeaseSettings.setBorrows(true, .host, in: defaults)
        #expect(WorkspaceLeaseSettings.servePolicy(in: defaults).classes == [.linuxVM])
        #expect(WorkspaceLeaseSettings.borrowPolicy(in: defaults).classes == [.scratchContainer])
        #expect(!WorkspaceLeaseSettings.serves(.host, in: defaults))
        #expect(!WorkspaceLeaseSettings.borrows(.host, in: defaults))
        #expect(WorkspaceLeaseSettings.serves(.linuxVM, in: defaults))
        #expect(!WorkspaceLeaseSettings.serves(.macOSVM, in: defaults))
    }

    @Test("an offer for a class the borrow setting does not allow is refused before anything is sent")
    func borrowRefusal() throws {
        let defaults = defaults()
        let spec = WorkspaceSpec.vm(VMSpec(
            name: "vm", guestOS: .linux, cpus: 2, memoryGiB: 2, idleTimeout: 1, guestUser: "u"))
        let session = SessionID(rawValue: "s")
        let worktree = WorkspaceLeaseWorktree(sessionID: session, projectUUID: UUID(), guestPath: "/w")
        let off = WorkspaceLeaseOfferBuilder(
            borrow: WorkspaceLeaseSettings.borrowPolicy(in: defaults), architecture: "arm64")
        do {
            _ = try off.offer(for: spec, session: session, ownerGeneration: 1, worktree: worktree)
            Issue.record("an offer was built with borrowing off")
        } catch let error as WorkspaceLeaseRefusalError {
            #expect(error.reason == .servingDisabled)
        }
        WorkspaceLeaseSettings.setBorrows(true, .linuxVM, in: defaults)
        let on = WorkspaceLeaseOfferBuilder(
            borrow: WorkspaceLeaseSettings.borrowPolicy(in: defaults), architecture: "arm64")
        #expect(try on.offer(for: spec, session: session, ownerGeneration: 1, worktree: worktree)
            .spec.workspaceClass == "linuxVM")
    }

    @Test("the earlier kill switch stays the master over the per-class borrow switches")
    func masterSwitch() {
        let defaults = defaults()
        WorkspaceLeaseSettings.setBorrows(true, .scratchContainer, in: defaults)
        #expect(WorkspaceLeaseSettings.borrows(.scratchContainer, in: defaults))
        defaults.set(false, forKey: WorkspaceLeaseSettings.borrowMasterKey)
        #expect(!WorkspaceLeaseSettings.borrows(.scratchContainer, in: defaults))
        #expect(WorkspaceLeaseSettings.borrowPolicy(in: defaults).classes.isEmpty)
        // Lending is a separate consent and is not touched by it.
        WorkspaceLeaseSettings.setServes(true, .scratchContainer, in: defaults)
        #expect(WorkspaceLeaseSettings.serves(.scratchContainer, in: defaults))
    }

    @Test("resource ceilings are optional and positive")
    func ceilings() {
        let defaults = defaults()
        #expect(WorkspaceLeaseSettings.servePolicy(in: defaults).maxCPUs == nil)
        defaults.set(2, forKey: WorkspaceLeaseSettings.maxCPUsKey)
        defaults.set(-4, forKey: WorkspaceLeaseSettings.maxMemoryGiBKey)
        let policy = WorkspaceLeaseSettings.servePolicy(in: defaults)
        #expect(policy.maxCPUs == 2 && policy.maxMemoryGiB == nil)
    }

    @Test("the pane offers a scratch container, a Linux VM and a macOS VM, each with its own keys")
    func paneEntries() {
        let entries = WorkspaceLeaseSettings.entries
        #expect(entries.map(\.id) == ["scratchContainer", "linuxVM", "macOSVM"])
        #expect(Set(entries.map(\.serveKey)).count == 3 && Set(entries.map(\.borrowKey)).count == 3)
        #expect(entries.allSatisfy { $0.serveKey.hasPrefix("nucleic.leases.serve.") })
        #expect(entries.allSatisfy { $0.borrowKey.hasPrefix("nucleic.leases.borrow.") })
    }

    // MARK: VM routing

    private final class Process: ProcessHandle, @unchecked Sendable {
        var stdoutLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
        var stderrLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
        var processID: Int32 { -1 }
        func writeLine(_ data: Data) throws {}
        func closeStdin() {}
        func sendSignal(_ sig: Int32) {}
        func wait() async -> Int32 { 0 }
    }

    private actor Grantors: WorkspaceLeaseClient {
        nonisolated let stream: AsyncStream<WorkspaceLeaseClientEvent>
        var offers: [(grantor: String, spec: WorkspaceLeaseSpec)] = []
        var commands: [LeaseExecRequest] = []
        let refuseAll: Bool

        init(refuseAll: Bool = false) {
            self.refuseAll = refuseAll
            (stream, _) = AsyncStream.makeStream()
        }

        func offer(_ offer: WorkspaceLeaseOffer, to grantor: String) async throws -> MeshWorkspaceLease {
            offers.append((grantor, offer.spec))
            if refuseAll { throw WorkspaceLeaseRefusalError(.capacity) }
            return MeshWorkspaceLease(
                local: WorkspaceLease(
                    id: offer.leaseID,
                    workspace: .init(
                        name: offer.spec.logicalName,
                        workspaceClass: offer.spec.requestedClass ?? .linuxVM),
                    physicalName: "remote", generation: 1, owner: offer.sessionID,
                    ownerGeneration: offer.ownerGeneration, acquiredAt: Date()),
                grantorDeviceID: grantor, borrowerDeviceID: "owner", grantorEpoch: "boot",
                architecture: "arm64", grantedAt: Date())
        }
        func exec(_ request: LeaseExecRequest) async throws -> any ProcessHandle {
            commands.append(request)
            return Process()
        }
        func release(_ leaseID: UUID) async {}
        nonisolated func events() -> AsyncStream<WorkspaceLeaseClientEvent> { stream }
    }

    private let session = SessionID(rawValue: "c5-vm")

    private func vmExec(_ os: WorkspaceGuestOS = .linux, refused: Bool = false) -> LeasedVMExec {
        LeasedVMExec(
            session: session, guestOS: os, logicalName: "nucleic-vm-1", cpus: 4, memoryGiB: 8,
            workdir: "/Users/dev/proj", argv: ["/bin/sh", "-c", "uname -a"], localRefused: refused)
    }

    private func leased(
        _ client: Grantors,
        shouldLeaseVM: @escaping @Sendable (LeasedVMExec) async -> Bool = { _ in true }
    ) -> NucleicLeasedWorkspaces {
        let leased = NucleicLeasedWorkspaces()
        leased.configure(.init(
            client: { client },
            offer: { spec, session, generation in
                // The app builds this with the borrow policy; the router only forwards it.
                try WorkspaceLeaseOfferBuilder(
                    borrow: WorkspaceLeaseBorrowPolicy(classes: [.linuxVM, .macOSVM, .scratchContainer]),
                    architecture: "arm64"
                ).offer(
                    for: spec, session: session, ownerGeneration: generation,
                    worktree: WorkspaceLeaseWorktree(
                        sessionID: session, projectUUID: UUID(), guestPath: "/Users/dev/proj"))
            },
            candidates: { _ in ["desk-mac"] },
            laneCursor: { _ in 3 },
            ownerGeneration: { _ in 2 },
            shouldLease: { _ in false },
            shouldLeaseVM: shouldLeaseVM))
        return leased
    }

    @Test("a VM command the app says to lease goes to the lender as the VM class, on the lane cursor")
    func vmRoutedToTheGrantor() async throws {
        let client = Grantors()
        let leased = leased(client)
        #expect(try await leased.routeVM(vmExec(.linux)) != nil)
        #expect(try await leased.routeVM(vmExec(.linux)) != nil)
        let offers = await client.offers
        #expect(offers.count == 1, "one lease serves both commands")
        #expect(offers[0].grantor == "desk-mac")
        #expect(offers[0].spec.workspaceClass == "linuxVM")
        #expect(offers[0].spec.logicalName == "nucleic-vm-1")
        #expect(offers[0].spec.worktree?.guestPath == "/Users/dev/proj")
        let commands = await client.commands
        #expect(commands.count == 2)
        #expect(commands.allSatisfy {
            $0.argv == ["/bin/sh", "-c", "uname -a"] && $0.workdir == "/Users/dev/proj" && $0.laneOpSeq == 3
        })

        // The macOS VM is its own class and its own lease.
        #expect(try await leased.routeVM(vmExec(.macOS)) != nil)
        let all = await client.offers
        #expect(all.count == 2 && all[1].spec.workspaceClass == "macOSVM")
    }

    @Test("a VM command the app keeps local, or that no lender takes, runs here")
    func vmFallsBack() async throws {
        let stay = Grantors()
        #expect(try await leased(stay, shouldLeaseVM: { _ in false }).routeVM(vmExec()) == nil)
        #expect(await stay.offers.isEmpty)
        let full = Grantors(refuseAll: true)
        #expect(try await leased(full).routeVM(vmExec()) == nil)
        #expect(await full.offers.count == 1)
        #expect(try await NucleicLeasedWorkspaces().routeVM(vmExec()) == nil, "unconfigured: nothing routed")
    }

    @Test("the deciding closure sees whether this Mac was already turned away")
    func refusalReachesTheDecision() async throws {
        let client = Grantors()
        let leased = leased(client, shouldLeaseVM: { $0.localRefused })
        #expect(try await leased.routeVM(vmExec(refused: false)) == nil)
        #expect(try await leased.routeVM(vmExec(refused: true)) != nil)
    }

    @Test("the endpoint's seam carries the VM router beside the container one")
    func endpointSeam() async throws {
        let route = NucleicLeasedExecRoute()
        #expect(try await route.vmRouter(vmExec()) == nil, "nothing installed routes nothing")
        route.installVM(route: { _ in Process() })
        #expect(try await route.vmRouter(vmExec()) != nil)
        route.installVM(route: nil)
        #expect(try await route.vmRouter(vmExec()) == nil)
    }

    // MARK: Viewer rows

    @Test("the viewer words a held lease, a lent one that is warm, and the parked count")
    func viewerRows() {
        let leaseA = UUID()
        let leaseB = UUID()
        let diagnostics = HydrangeaLeaseDiagnostics(
            held: [HydrangeaLeaseRow(
                leaseID: leaseA, role: .held, grantorDeviceID: "desk", borrowerDeviceID: "me",
                sessionID: session, workspaceClass: "linuxVM", kind: "run", architecture: "arm64",
                parkedCount: 2)],
            served: [HydrangeaLeaseRow(
                leaseID: leaseB, role: .served, grantorDeviceID: "me", borrowerDeviceID: "laptop",
                sessionID: session, state: .warmForAdoption, parkedCount: 1)],
            pendingOffers: 1)
        let model = WorkspaceLeaseViewerModel(diagnostics, label: { ["desk": "Desk Mac", "laptop": "Laptop"][$0] ?? $0 })
        #expect(!model.isEmpty)
        #expect(model.summary == "1 held, 1 lent, 1 offer waiting")
        let held = model.held[0]
        #expect(held.id == leaseA && held.held)
        #expect(held.title == "Linux VMs")
        #expect(held.detail == "from Desk Mac · run · arm64")
        #expect(held.state == "Active" && !held.isWarm)
        #expect(held.parked == "2 parked edits")
        let served = model.served[0]
        #expect(!served.held)
        #expect(served.title == "Session checkout", "a lane-only record does not name the class")
        #expect(served.detail == "to Laptop")
        #expect(served.state == "Warm, awaiting adoption" && served.isWarm)
        #expect(served.parked == "1 parked edit")
        #expect(WorkspaceLeaseViewerModel(HydrangeaLeaseDiagnostics(), label: { $0 }).isEmpty)
    }

    // MARK: Per-project borrow

    @Test("a project borrows by default, and opting one out leaves the others and the master alone")
    func projectBorrowOverride() {
        let defaults = defaults()
        let a = ProjectID(rawValue: "proj-a")
        let b = ProjectID(rawValue: "proj-b")
        #expect(WorkspaceLeaseSettings.projectBorrows(a, in: defaults))
        WorkspaceLeaseSettings.setProjectBorrows(false, a, in: defaults)
        #expect(!WorkspaceLeaseSettings.projectBorrows(a, in: defaults))
        #expect(WorkspaceLeaseSettings.projectBorrows(b, in: defaults))
        #expect(defaults.object(forKey: "nucleic.leases.borrow.project.proj-a") as? Bool == false)
        // The override is no class switch: it neither grants nor removes a class.
        #expect(WorkspaceLeaseSettings.borrowPolicy(in: defaults).classes.isEmpty)
        WorkspaceLeaseSettings.setBorrows(true, .linuxVM, in: defaults)
        #expect(WorkspaceLeaseSettings.borrows(.linuxVM, in: defaults))
        // The master still wins over an on project.
        defaults.set(false, forKey: WorkspaceLeaseSettings.borrowMasterKey)
        #expect(WorkspaceLeaseSettings.projectBorrows(b, in: defaults))
        #expect(!WorkspaceLeaseSettings.borrows(.linuxVM, in: defaults))
        WorkspaceLeaseSettings.setProjectBorrows(true, a, in: defaults)
        #expect(WorkspaceLeaseSettings.projectBorrows(a, in: defaults))
        #expect(defaults.object(forKey: "nucleic.leases.borrow.project.proj-a") == nil)
    }
}
