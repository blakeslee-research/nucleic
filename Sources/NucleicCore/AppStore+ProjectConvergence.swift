import Foundation
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaNode

/// Live project convergence, phase 1 ("follow the lane"). See `ProjectConvergenceFollower` for the
/// Git rules and docs/HYDRANGEA_MATERIALIZATION.md for the lanes it reads.
///
/// Every holder of a project's checkout pins every writer's lanes for that project
/// (`HydrangeaService.checkoutHolderDecision`), so another device's newer history and root heads
/// land in the local shard store. This loop turns them into refs and files: for each local project
/// and each namespace it reads (its own, plus the origin namespace a materialized copy is bound
/// to), it asks for every other writer's validated pin, indexes the pin's objects, and hands it to
/// the follower under the project's integration writer lease, so a merge or a capture never
/// observes a half-moved checkout.
///
/// Phase 1 latency is the writer's capture cadence plus `projectConvergenceInterval`; Done and a
/// landed merge poke the capture so that edge is immediate. Later phases replace the poll with a
/// watcher-driven op stream.
extension AppStore {
    static let projectConvergenceInterval: Duration = .seconds(2)

    /// Idempotent; started from `startAutoArchivePolling()` at launch.
    func startProjectConvergencePolling() {
        guard projectConvergenceTask == nil else { return }
        projectConvergenceTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.runProjectConvergencePass()
                try? await Task.sleep(for: AppStore.projectConvergenceInterval)
            }
        }
    }

    /// One pass over every local project. Serial by construction (the loop awaits it), so two
    /// passes never apply to the same checkout at once.
    func runProjectConvergencePass() async {
        guard hydrangeaDurabilityPort != nil, hydrangeaNode != nil else { return }
        let bindings = (try? await database.hydrangeaNamespaceBindings()) ?? []
        for project in projects {
            guard !Task.isCancelled else { return }
            _ = await convergeProject(project, bindings: bindings)
        }
    }

    /// Follow every other writer's lanes for one project, returning the pins that were current
    /// (applied or not) so a caller can check them. Takes and releases the project's integration
    /// writer per pin, so it must not be called while that writer is held.
    @discardableResult
    func convergeProject(
        _ project: Project, bindings: [HydrangeaMaterializedNamespaceBinding]
    ) async -> [HydrangeaMaterializationPin] {
        guard let port = hydrangeaDurabilityPort, let node = hydrangeaNode else { return [] }
        let localUUID = UUID(uuidString: project.id.rawValue)
            ?? HydrangeaService.derivedUUID(fromLegacyID: project.id.rawValue)
        let bound = bindings.filter { $0.localProjectID == project.id }
        // The root checkout's uncommitted state follows the device this copy was materialized
        // from. A project with no binding is an origin; in phase 1 it follows refs only.
        let rootSource = bound.first?.sourceDeviceID
        var namespaces = [localUUID]
        for binding in bound where !namespaces.contains(binding.sourceProjectUUID) {
            namespaces.append(binding.sourceProjectUUID)
        }
        var current: [HydrangeaMaterializationPin] = []
        for namespace in namespaces {
            guard case .success(let pins)? = await port.followablePins(projectUUID: namespace)
            else { continue }
            current.append(contentsOf: pins)
            for pin in pins {
                let key = "\(project.id.rawValue)|\(namespace.uuidString)|\(pin.sourceDeviceID)"
                let identity = pin.history.manifestID + "/" + pin.rootCheckout.manifestID
                guard projectConvergenceApplied[key] != identity else { continue }
                if await followPin(
                    pin, project: project, followRoot: pin.sourceDeviceID == rootSource,
                    fence: node.projectMutationFence, fenceUUID: localUUID, port: port)
                {
                    projectConvergenceApplied[key] = identity
                }
            }
        }
        return current
    }

    /// Run with the mesh ref lease held, before a merge into `lease.branch`: bring this Mac's copy
    /// of the target up to every other writer's, so the merge starts from the mesh's tip rather
    /// than this Mac's last view of it. Throws when the target stays behind — a merge from a stale
    /// tip would only be parked as a divergence everywhere else.
    func convergeBeforeIntegration(_ lease: MeshRefLease) async throws {
        let bindings = (try? await database.hydrangeaNamespaceBindings()) ?? []
        let ref = "refs/heads/\(lease.branch)"
        let git = GitRunner()
        let deadline = Date().addingTimeInterval(Self.integrationConvergenceTimeout)
        var behind: [String] = []
        repeat {
            let pins = await convergeProject(lease.project, bindings: bindings)
            behind = []
            let local = try? await git.checked(
                ["rev-parse", "--verify", "-q", ref], in: lease.project.rootPath)
            for pin in pins {
                guard let tip = pin.branches.first(where: { $0.ref == ref })?.tipSHA else {
                    continue
                }
                guard let local, !local.isEmpty else {
                    behind.append(pin.sourceDeviceID)
                    continue
                }
                if tip == local { continue }
                // Strictly behind only: the follower has not fast-forwarded us yet. A divergence
                // (neither contains the other) was already parked by the follower and predates
                // the lease; holding every merge hostage to it would stop shipping altogether.
                let pending = try? await git.run(
                    ["merge-base", "--is-ancestor", local, tip], in: lease.project.rootPath)
                if pending?.ok == true { behind.append(pin.sourceDeviceID) }
            }
            if behind.isEmpty { return }
            try? await Task.sleep(for: .seconds(2))
        } while Date() < deadline
        throw MeshRefLeaseUnavailable(
            description: "\(lease.branch) here is behind \(behind.sorted().joined(separator: ", "))"
                + " and did not catch up; merge again once it has synced")
    }

    /// How long a merge holding the ref lease waits for its target to catch up with the mesh.
    static let integrationConvergenceTimeout: TimeInterval = 120

    /// Apply one pin; true when it is fully applied (nothing deferred), so the pass can skip it
    /// until the writer's lanes move again.
    private func followPin(
        _ pin: HydrangeaMaterializationPin, project: Project, followRoot: Bool,
        fence: HydrangeaProjectMutationFence, fenceUUID: UUID, port: HydrangeaNodeDurabilityPort
    ) async -> Bool {
        let lease: HydrangeaProjectWriterLease
        do {
            lease = try await fence.acquireWriter(
                projectUUID: fenceUUID, reason: "converge-follow")
        } catch {
            return false
        }
        let complete = await followPinHoldingLease(
            pin, project: project, followRoot: followRoot, port: port)
        await fence.releaseWriter(lease)
        return complete
    }

    private func followPinHoldingLease(
        _ pin: HydrangeaMaterializationPin, project: Project, followRoot: Bool,
        port: HydrangeaNodeDurabilityPort
    ) async -> Bool {
        let objects: HydrangeaPinnedCheckoutObjects
        switch await port.applyFollowedPinObjects(pin, repositoryPath: project.rootPath) {
        case .success(let value)?:
            objects = value
        case .failure(let error)?:
            logProjectConvergence(project, pin, "objects not applied: \(error)")
            return false
        case nil:
            return false
        }
        do {
            let report = try await ProjectConvergenceFollower().follow(
                pin, objects: objects, repoPath: project.rootPath, followRoot: followRoot)
            var complete = true
            var notes: [String] = []
            for (ref, outcome) in report.refs.sorted(by: { $0.key < $1.key }) {
                switch outcome {
                case .unchanged, .localAhead:
                    break
                case .created, .fastForwarded:
                    notes.append("\(ref) \(outcome)")
                case .checkedOutElsewhere, .diverged:
                    notes.append("\(ref) \(outcome)")
                case .deferredDirtyRoot:
                    // The root replay may already have carried it; only a non-replayed root
                    // leaves the branch behind.
                    if case .replayed = report.root {} else { complete = false }
                    notes.append("\(ref) \(outcome)")
                }
            }
            switch report.root {
            case .notFollowed, .alreadyConverged:
                break
            case .replayed:
                notes.append("root \(report.root)")
            case .deferred:
                complete = false
                notes.append("root \(report.root)")
            }
            if !notes.isEmpty { logProjectConvergence(project, pin, notes.joined(separator: "; ")) }
            return complete
        } catch {
            logProjectConvergence(project, pin, "follow failed: \(error)")
            return false
        }
    }

    /// Logged on change only: a deferred root is retried every pass, and an unconditional line
    /// would repeat forever (the lock-fence lesson).
    private func logProjectConvergence(
        _ project: Project, _ pin: HydrangeaMaterializationPin, _ message: String
    ) {
        let key = "\(project.id.rawValue)|\(pin.sourceDeviceID)"
        guard projectConvergenceLastNote[key] != message else { return }
        projectConvergenceLastNote[key] = message
        print("convergence: project=\(project.name) writer=\(pin.sourceDeviceID) \(message)")
    }
}
