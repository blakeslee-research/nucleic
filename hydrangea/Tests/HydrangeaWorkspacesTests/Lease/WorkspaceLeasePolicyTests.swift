import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// C5 §8.20: the per-class consents, the borrower's offer builder and the grantor's resolver.
@Suite("C5 lease policy: settings defaults, offer builder, spec resolver")
struct WorkspaceLeasePolicyTests {
    private let session = SessionID(rawValue: "A1B2C3D4-0000-4000-8000-000000000001")
    private let worktree = WorkspaceLeaseWorktree(
        sessionID: SessionID(rawValue: "A1B2C3D4-0000-4000-8000-000000000001"),
        projectUUID: UUID(uuidString: "00000000-0000-4000-8000-0000000000AA")!,
        guestPath: "/work/tree")

    private func container(
        role: WorkspaceClass = .scratchContainer, name: String = "nucleic-a1b2c3d4-scratch-1",
        uid: Int? = nil
    ) -> WorkspaceSpec {
        .container(ContainerSpec(
            name: name, image: "ghcr.io/example/img:1", mounts: [.init(host: "/h", container: "/h", readOnly: false)],
            workdir: "/work/tree", env: ["K": "V"], idleTimeout: 60, agentHomeStaging: "",
            agentHomeWritable: "", cpus: 6, memoryGiB: 12, runAsUID: uid, runAsGID: uid, role: role))
    }

    private func vm(_ os: WorkspaceGuestOS) -> WorkspaceSpec {
        .vm(VMSpec(
            name: "nucleic-vm-1", guestOS: os, cpus: 8, memoryGiB: 16, diskGiB: 80,
            mounts: [.init(host: "/h", name: "share", readOnly: false)], workdir: "/work/tree",
            env: ["A": "B"], idleTimeout: 60, guestUser: "me",
            baseImage: VMBaseImageRef(guestOS: os, variant: "pinned")))
    }

    private let defaults = PolicyWorkspaceLeaseSpecResolver.Defaults(containerImage: "default-img")

    private func resolver(
        _ policy: WorkspaceLeaseServePolicy, arch: String = "arm64", emulated: Set<String> = []
    ) -> PolicyWorkspaceLeaseSpecResolver {
        PolicyWorkspaceLeaseSpecResolver(
            policy: { policy }, hostArchitecture: arch, emulatedArchitectures: emulated,
            defaults: defaults)
    }

    private func offer(_ spec: WorkspaceLeaseSpec) -> WorkspaceLeaseOffer {
        WorkspaceLeaseOffer(leaseID: UUID(), sessionID: session, ownerGeneration: 3, spec: spec)
    }

    // MARK: defaults

    @Test("serve and borrow are off by default and the host is never leasable")
    func defaultsAreOff() {
        #expect(WorkspaceLeaseServePolicy().classes.isEmpty)
        #expect(WorkspaceLeaseServePolicy.off.leasable.isEmpty)
        #expect(WorkspaceLeaseBorrowPolicy().classes.isEmpty)
        for kind in WorkspaceClass.allCases {
            #expect(!WorkspaceLeaseServePolicy.off.serves(kind))
            #expect(!WorkspaceLeaseBorrowPolicy.off.allows(kind))
        }
        let everything = Set(WorkspaceClass.allCases)
        #expect(!WorkspaceLeaseServePolicy(classes: everything).serves(.host))
        #expect(!WorkspaceLeaseServePolicy(classes: everything).leasable.contains(.host))
        #expect(!WorkspaceLeaseBorrowPolicy(classes: everything).allows(.host))
    }

    // MARK: the borrower's offer

    @Test("an offer is built only for a class the borrow policy allows")
    func borrowRefusal() throws {
        let off = WorkspaceLeaseOfferBuilder(borrow: .off, architecture: "arm64")
        for spec in [container(), vm(.linux), vm(.macOS)] {
            #expect(throws: WorkspaceLeaseRefusalError.self) {
                _ = try off.offer(for: spec, session: session, ownerGeneration: 3, worktree: worktree)
            }
        }
        // A refusal for a class that is off names `servingDisabled`; the host is `unsupportedClass`.
        do { _ = try off.offer(for: container(), session: session, ownerGeneration: 3, worktree: nil) }
        catch let error as WorkspaceLeaseRefusalError { #expect(error.reason == .servingDisabled) }
        do { _ = try off.offer(for: .host, session: session, ownerGeneration: 3, worktree: nil) }
        catch let error as WorkspaceLeaseRefusalError { #expect(error.reason == .unsupportedClass) }

        // Only the opted-in class is built.
        let linux = WorkspaceLeaseOfferBuilder(
            borrow: WorkspaceLeaseBorrowPolicy(classes: [.linuxVM]), architecture: "aarch64")
        _ = try linux.offer(for: vm(.linux), session: session, ownerGeneration: 3, worktree: worktree)
        #expect(throws: WorkspaceLeaseRefusalError.self) {
            _ = try linux.offer(for: vm(.macOS), session: session, ownerGeneration: 3, worktree: worktree)
        }
        #expect(throws: WorkspaceLeaseRefusalError.self) {
            _ = try linux.offer(for: container(), session: session, ownerGeneration: 3, worktree: worktree)
        }
    }

    @Test("the container offer is portable: no mount, no host path, the owner's path as the worktree")
    func containerOffer() throws {
        let builder = WorkspaceLeaseOfferBuilder(
            borrow: WorkspaceLeaseBorrowPolicy(classes: [.scratchContainer]), architecture: "aarch64")
        let offer = try builder.offer(
            for: container(uid: 501), session: session, ownerGeneration: 7, worktree: worktree)
        #expect(offer.sessionID == session)
        #expect(offer.ownerGeneration == 7)
        let spec = offer.spec
        #expect(spec.workspaceClass == "scratchContainer")
        #expect(spec.architectures == ["arm64"])
        #expect(!spec.allowsEmulation)
        #expect(spec.logicalName == "nucleic-a1b2c3d4-scratch-1")
        #expect(spec.image == "ghcr.io/example/img:1")
        #expect(spec.cpus == 6 && spec.memoryGiB == 12 && spec.diskGiB == nil)
        #expect(spec.workdir == "/work/tree")
        #expect(spec.env == ["K": "V"])
        #expect(spec.guestUser == WorkspaceLeaseUser(uid: 501, gid: 501))
        #expect(spec.worktree == worktree)
        // The encoded offer carries nothing the borrower's disk names beyond the worktree path.
        let text = String(decoding: try ProtocolJSON.encode(offer), as: UTF8.self)
        #expect(!text.contains("\"/h\""))
        #expect(!text.contains("mounts"))
    }

    @Test("a VM offer names the guest OS class, the base variant and the disk, and no share")
    func vmOffer() throws {
        let builder = WorkspaceLeaseOfferBuilder(
            borrow: WorkspaceLeaseBorrowPolicy(classes: [.linuxVM, .macOSVM]), architecture: "arm64",
            allowsEmulation: true)
        let linux = try builder.offer(
            for: vm(.linux), session: session, ownerGeneration: nil, worktree: worktree).spec
        #expect(linux.workspaceClass == "linuxVM")
        #expect(linux.image == "pinned")
        #expect(linux.cpus == 8 && linux.memoryGiB == 16 && linux.diskGiB == 80)
        #expect(linux.allowsEmulation)
        #expect(linux.guestUser == nil)
        #expect(try builder.offer(
            for: vm(.macOS), session: session, ownerGeneration: nil, worktree: nil).spec.workspaceClass
            == "macOSVM")
        // An unset base variant asks for the grantor's default.
        let plain = WorkspaceSpec.vm(VMSpec(
            name: "n", guestOS: .linux, cpus: 2, memoryGiB: 2, idleTimeout: 1, guestUser: "u"))
        #expect(try builder.offer(for: plain, session: session, ownerGeneration: nil, worktree: nil).spec.image == nil)
    }

    // MARK: the grantor's resolver

    @Test("a class the policy does not serve is refused servingDisabled; the host unsupportedClass")
    func serveRefusal() async throws {
        let all = Set(WorkspaceClass.allCases)
        let cases: [(String, WorkspaceLeaseServePolicy, WorkspaceLeaseRefusal)] = [
            ("scratchContainer", .off, .servingDisabled),
            ("scratchContainer", WorkspaceLeaseServePolicy(classes: [.linuxVM]), .servingDisabled),
            ("linuxVM", WorkspaceLeaseServePolicy(classes: [.scratchContainer, .macOSVM]), .servingDisabled),
            ("macOSVM", .off, .servingDisabled),
            ("host", WorkspaceLeaseServePolicy(classes: all), .unsupportedClass),
            ("quantumVM", WorkspaceLeaseServePolicy(classes: all), .unsupportedClass),
        ]
        for (kind, policy, reason) in cases {
            let spec = WorkspaceLeaseSpec(workspaceClass: kind, architectures: ["arm64"], logicalName: "n")
            do {
                _ = try await resolver(policy).resolve(spec, for: offer(spec))
                Issue.record("\(kind) resolved under \(policy.classes)")
            } catch let error as WorkspaceLeaseRefusalError {
                #expect(error.reason == reason, "\(kind): \(error.reason.rawValue)")
            }
        }
    }

    @Test("the policy is read per offer: turning a class off refuses the next one")
    func policyIsLive() async throws {
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var value = WorkspaceLeaseServePolicy(classes: [.scratchContainer])
            var policy: WorkspaceLeaseServePolicy {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }
        let box = Box()
        let live = PolicyWorkspaceLeaseSpecResolver(
            policy: { box.policy }, hostArchitecture: "arm64", defaults: defaults)
        let spec = WorkspaceLeaseSpec(
            workspaceClass: .scratchContainer, architectures: ["arm64"], logicalName: "n")
        _ = try await live.resolve(spec, for: offer(spec))
        box.policy = .off
        await #expect(throws: WorkspaceLeaseRefusalError.self) {
            _ = try await live.resolve(spec, for: offer(spec))
        }
    }

    @Test("architectures: native first, emulation only when asked and available")
    func architectureTable() async throws {
        let serve = WorkspaceLeaseServePolicy(classes: [.scratchContainer])
        struct Row { let wanted: [String]; let emulation: Bool; let emulated: Set<String>
            let expect: (String, Bool)? }
        let rows = [
            Row(wanted: ["arm64"], emulation: false, emulated: [], expect: ("arm64", false)),
            Row(wanted: ["aarch64"], emulation: false, emulated: [], expect: ("arm64", false)),
            Row(wanted: [], emulation: false, emulated: [], expect: ("arm64", false)),
            Row(wanted: ["x86_64", "arm64"], emulation: false, emulated: ["x86_64"], expect: ("arm64", false)),
            Row(wanted: ["x86_64"], emulation: false, emulated: ["x86_64"], expect: nil),
            Row(wanted: ["amd64"], emulation: true, emulated: ["x86_64"], expect: ("x86_64", true)),
            Row(wanted: ["x86_64"], emulation: true, emulated: [], expect: nil),
            Row(wanted: ["riscv64"], emulation: true, emulated: ["x86_64"], expect: nil),
        ]
        for row in rows {
            let spec = WorkspaceLeaseSpec(
                workspaceClass: .scratchContainer, architectures: row.wanted,
                allowsEmulation: row.emulation, logicalName: "n")
            let resolver = resolver(serve, emulated: row.emulated)
            if let expected = row.expect {
                let resolution = try await resolver.resolve(spec, for: offer(spec))
                #expect(resolution.architecture == expected.0 && resolution.emulated == expected.1,
                        "\(row.wanted)")
            } else {
                do {
                    _ = try await resolver.resolve(spec, for: offer(spec))
                    Issue.record("\(row.wanted) resolved")
                } catch let error as WorkspaceLeaseRefusalError {
                    #expect(error.reason == .unsupportedArchitecture)
                }
            }
        }
    }

    @Test("a container resolves to the hosted name, the requested image, clamped resources, no mounts")
    func containerResolution() async throws {
        let serve = WorkspaceLeaseServePolicy(classes: [.scratchContainer], maxCPUs: 2, maxMemoryGiB: 3)
        let spec = WorkspaceLeaseSpec(
            workspaceClass: .scratchContainer, architectures: ["arm64"],
            logicalName: "nucleic-a1b2c3d4-scratch-1", image: "ghcr.io/example/img:1", cpus: 6,
            memoryGiB: 12, workdir: "/work/tree", env: ["K": "V"],
            guestUser: WorkspaceUser(uid: 501, gid: 20), worktree: worktree)
        let resolution = try await resolver(serve).resolve(spec, for: offer(spec))
        guard case .container(let resolved) = resolution.spec else { Issue.record("not a container"); return }
        #expect(resolved.name == WorkspaceLeaseNaming.hostedName(
            session: session, logicalName: "nucleic-a1b2c3d4-scratch-1"))
        #expect(resolved.name.hasPrefix("lease-a1b2c3d4-"))
        #expect(resolved.image == "ghcr.io/example/img:1")
        #expect(resolved.cpus == 2 && resolved.memoryGiB == 3)
        #expect(resolved.mounts.isEmpty)
        #expect(resolved.role == .scratchContainer)
        #expect(resolved.workdir == "/work/tree" && resolved.env == ["K": "V"])
        #expect(resolved.runAsUID == 501 && resolved.runAsGID == 20)
        #expect(resolution.guestWorktreePath == "/work/tree")
        #expect(resolution.architecture == "arm64" && !resolution.emulated)

        // Nothing named: the host's image and defaults, the worktree as the workdir.
        let bare = WorkspaceLeaseSpec(
            workspaceClass: .scratchContainer, architectures: [], logicalName: "x", worktree: worktree)
        guard case .container(let fallback) = try await resolver(serve).resolve(bare, for: offer(bare)).spec
        else { Issue.record("not a container"); return }
        #expect(fallback.image == "default-img")
        #expect(fallback.workdir == "/work/tree")
        #expect(fallback.cpus == 2 && fallback.memoryGiB == 3)
        #expect(fallback.runAsUID == nil)
    }

    @Test("a VM resolves to its guest OS, the host's account, the base variant and a clamped disk")
    func vmResolution() async throws {
        let serve = WorkspaceLeaseServePolicy(classes: [.linuxVM, .macOSVM], maxCPUs: 4, maxDiskGiB: 40)
        let linux = WorkspaceLeaseSpec(
            workspaceClass: .linuxVM, architectures: ["arm64"], logicalName: "vm-1", image: "pinned",
            cpus: 8, memoryGiB: 16, diskGiB: 80, workdir: "/w", env: ["A": "B"], worktree: worktree)
        let resolution = try await resolver(serve).resolve(linux, for: offer(linux))
        guard case .vm(let resolved) = resolution.spec else { Issue.record("not a vm"); return }
        #expect(resolved.guestOS == .linux && resolved.workspaceClass == .linuxVM)
        #expect(resolved.cpus == 4 && resolved.memoryGiB == 16 && resolved.diskGiB == 40)
        #expect(resolved.baseImage == VMBaseImageRef(guestOS: .linux, variant: "pinned"))
        #expect(resolved.guestUser == "agent")
        #expect(resolved.mounts.isEmpty)
        #expect(resolved.workdir == "/w" && resolved.env == ["A": "B"])
        #expect(resolution.guestWorktreePath == "/work/tree")

        let mac = WorkspaceLeaseSpec(workspaceClass: .macOSVM, architectures: ["arm64"], logicalName: "vm-2")
        guard case .vm(let macResolved) = try await resolver(serve).resolve(mac, for: offer(mac)).spec
        else { Issue.record("not a vm"); return }
        #expect(macResolved.guestOS == .macOS && macResolved.workspaceClass == .macOSVM)
        #expect(macResolved.baseImage == .default(for: .macOS))
        #expect(macResolved.diskGiB == nil)
    }

    @Test("the hosted name is stable across an adoption and safe as a token")
    func hostedName() {
        let a = WorkspaceLeaseNaming.hostedName(session: session, logicalName: "Scratch Box #1")
        #expect(a == WorkspaceLeaseNaming.hostedName(session: session, logicalName: "Scratch Box #1"))
        #expect(a == "lease-a1b2c3d4-scratch-box--1")
        #expect(a.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") })
        #expect(a != WorkspaceLeaseNaming.hostedName(
            session: SessionID(rawValue: "FFFFFFFF-0000-4000-8000-000000000001"), logicalName: "Scratch Box #1"))
        #expect(WorkspaceLeaseNaming.hostedName(session: session, logicalName: "///") == "lease-a1b2c3d4-workspace")
        #expect(WorkspaceLeaseNaming.hostedName(
            session: session, logicalName: String(repeating: "x", count: 200)).count <= 6 + 8 + 1 + 40)
    }
}
