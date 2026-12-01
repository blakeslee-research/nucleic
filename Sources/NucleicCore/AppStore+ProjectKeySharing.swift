import Foundation
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaNode

// MARK: - Per-dispatch project-key delivery (HYDRANGEA_MATERIALIZATION §5.1)
//
// A Mac never receives a project-key *bundle* (that is the runner path, slice-4 §4.3), so a paired
// Mac that has not enrolled a project itself cannot decrypt its shards and falls out of the
// materializer tier. With the user's consent the origin seals the pin's keys to that one Mac with
// each materialization request instead. The destination holds them as *delivered* keys: usable
// for decryption, never escrowed to its own iCloud Keychain, never re-sealed to its runners, and
// never re-delivered onward.

/// What the user allowed for one paired Mac.
public struct ProjectKeySharingGrant: Codable, Sendable, Equatable {
    /// Seal the keys of any project this Mac dispatches to that Mac, without asking.
    public var allProjects: Bool
    /// Projects the user allowed individually.
    public var projects: Set<UUID>
    /// Projects the user declined. Only suppresses the prompt; `allProjects` still wins.
    public var declinedProjects: Set<UUID>

    public init(
        allProjects: Bool = false, projects: Set<UUID> = [], declinedProjects: Set<UUID> = []
    ) {
        self.allProjects = allProjects
        self.projects = projects
        self.declinedProjects = declinedProjects
    }

    public func allows(_ projectUUID: UUID) -> Bool {
        allProjects || projects.contains(projectUUID)
    }

    public var isEmpty: Bool { !allProjects && projects.isEmpty && declinedProjects.isEmpty }

    enum CodingKeys: String, CodingKey { case allProjects, projects, declinedProjects }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        allProjects = try c.decodeIfPresent(Bool.self, forKey: .allProjects) ?? false
        projects = try c.decodeIfPresent(Set<UUID>.self, forKey: .projects) ?? []
        declinedProjects = try c.decodeIfPresent(Set<UUID>.self, forKey: .declinedProjects) ?? []
    }
}

/// Device-local persistence for the grants. Deliberately not synced: consent is this Mac's
/// statement about where *its* keys may go.
public enum ProjectKeySharingSettings {
    public static let key = "nucleic.hydrangea.projectKeySharing"

    static func load() -> [String: ProjectKeySharingGrant] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let grants = try? JSONDecoder().decode(
                [String: ProjectKeySharingGrant].self, from: data)
        else { return [:] }
        return grants
    }

    static func save(_ grants: [String: ProjectKeySharingGrant]) {
        let kept = grants.filter { !$0.value.isEmpty }
        guard !kept.isEmpty, let data = try? JSONEncoder().encode(kept) else {
            UserDefaults.standard.removeObject(forKey: key)
            return
        }
        UserDefaults.standard.set(data, forKey: key)
    }
}

/// The question the app puts to the user when a dispatch could reproduce a project on a paired
/// Mac from shards, but only if this Mac shares the project's key with it.
public struct ProjectKeySharingRequest: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let deviceID: String
    public let deviceName: String
    public let projectUUID: UUID
    public let projectName: String
}

public enum ProjectKeySharingDecision: Sendable, Equatable {
    case thisProject
    case allProjects
    case decline
}

extension AppStore {
    /// How long an unanswered prompt holds a dispatch before it proceeds without the key.
    static let projectKeySharingPromptTimeout: Duration = .seconds(120)
    /// How long an unanswered prompt stays quiet for the same Mac and project.
    static let projectKeySharingReaskInterval: TimeInterval = 600

    // MARK: Consent

    /// Paired hosts this Mac could seal `pin`'s keys to: paired as a Mac or a runner, a sealing
    /// key learned from their own credential manifest, and not already advertising custody of
    /// every generation the pin needs. `consented` further requires, for a Mac, a grant covering
    /// the project. Whether this Mac holds the keys is checked separately, asynchronously.
    ///
    /// A runner needs no grant: every paired runner is already sent this Mac's whole project-key
    /// bundle (slice-4 §4.3, `managedCredentialKinds(for: .cloud)`), so sealing the same keys to it
    /// for one request discloses nothing the user hasn't already handed it. What per-request
    /// delivery adds is timing — a runner whose bundle hasn't landed yet (just paired, a bundle
    /// revision in flight, a project enrolled since the last push) can still rebuild the project
    /// from Hydrangea instead of falling back to cloning or parking.
    func projectKeySharingHostIDs(
        for pin: HydrangeaMaterializationPin, consented: Bool
    ) -> Set<String> {
        guard pin.sourceDeviceID == castOriginID else { return [] }
        let required = pin.requiredKeyGenerations
        var hostIDs: Set<String> = []
        for (hostID, presence) in runnerPresenceByHost where hostID != castOriginID {
            guard presence.kind.canOwnSessions,
                  // T3 (tenancy plan §7.1.2 table F): a guest pin is never a key recipient,
                  // whatever kind it declares. Per-dispatch delivery to guest runners is T7.
                  pairedDevices.contains(where: {
                      $0.deviceID == hostID && $0.kind == presence.kind && !$0.isGuest
                  }),
                  learnedCredentialSealingKey(for: hostID)?.count == 32
            else { continue }
            guard !required.isSubset(of: Self.advertisedProjectKeys(presence)) else { continue }
            if consented, !Self.projectKeySharingNeedsNoGrant(presence.kind),
               projectKeySharingGrants[hostID]?.allows(pin.projectUUID) != true { continue }
            hostIDs.insert(hostID)
        }
        return hostIDs
    }

    /// Runners already hold every key this Mac would seal to them (see above); only a Mac's
    /// delivery is a new disclosure the user has to allow.
    static func projectKeySharingNeedsNoGrant(_ kind: PeerKind) -> Bool {
        kind == .cloud
    }

    /// The composer's key supply: consented Macs plus the ones a send would ask about. A Mac the
    /// user declined for this project is left out, so the preview never promises a materializer
    /// the send will refuse; the quiet period after an unanswered prompt is not, because the
    /// preview cannot tell it from a first ask and the send simply parks until it lapses.
    func projectKeySharingPreviewHostIDs(for pin: HydrangeaMaterializationPin) -> Set<String> {
        projectKeySharingHostIDs(for: pin, consented: false).filter { hostID in
            guard let grant = projectKeySharingGrants[hostID] else { return true }
            return grant.allows(pin.projectUUID)
                || !grant.declinedProjects.contains(pin.projectUUID)
        }
    }

    /// The key generations a presence card claims custody of, normalized the way
    /// `requiredKeyGenerations` is (generation 0 is the legacy spelling of 1).
    static func advertisedProjectKeys(
        _ presence: RunnerPresence
    ) -> Set<HydrangeaDecryptableProjectKey> {
        Set(presence.decryptableProjectKeyGenerations.map {
            HydrangeaDecryptableProjectKey(
                projectUUID: $0.projectUUID, generation: max($0.generation, 1))
        })
    }

    /// The keys to send with an explicit "Here" materialization for `deviceID` (§5.1.1).
    ///
    /// That request is the user choosing, on a paired Mac with control of this one, to run this
    /// project over there — so it stands as consent for this one project and is recorded as such,
    /// the same grant the prompt's "This project" answer writes. Returns `[]` when the Mac already
    /// holds every generation the pin needs, and nil when it doesn't and this Mac can't supply
    /// them (not a paired Mac with a learned sealing key, or keys this Mac doesn't own).
    func projectKeysForRequestedMaterialization(
        pin: HydrangeaMaterializationPin, deviceID: String, acquisitionRequestID: String
    ) async -> [WireHydrangeaSealedProjectKey]? {
        guard let presence = runnerPresenceByHost[deviceID] else { return nil }
        if pin.requiredKeyGenerations.isSubset(of: Self.advertisedProjectKeys(presence)) {
            return []
        }
        guard projectKeySharingHostIDs(for: pin, consented: false).contains(deviceID),
              await deliverableProjectKeys(for: pin) != nil
        else { return nil }
        if projectKeySharingGrants[deviceID]?.allows(pin.projectUUID) != true {
            recordProjectKeySharing(.thisProject, deviceID: deviceID, projectUUID: pin.projectUUID)
            meshDiag(.dispatch, "project-key sharing granted by an explicit Here request",
                     detail: "\(deviceID.prefix(8))")
        }
        let sealed = await sealProjectKeys(
            for: pin, to: deviceID, acquisitionRequestID: acquisitionRequestID)
        return sealed.isEmpty ? nil : sealed
    }

    /// Record the user's answer to the open prompt (or to a Settings change) and release the
    /// dispatch waiting on it.
    public func answerProjectKeySharing(_ decision: ProjectKeySharingDecision) {
        guard let request = projectKeySharingRequest else { return }
        recordProjectKeySharing(
            decision, deviceID: request.deviceID, projectUUID: request.projectUUID)
        resolveProjectKeySharing(request.id, decision)
    }

    /// Settings ▸ per-Mac toggle: share every project's key with that Mac, or stop sharing any.
    /// Turning it off also withdraws individually allowed projects.
    public func setProjectKeySharing(allProjects: Bool, for deviceID: String) {
        var grant = projectKeySharingGrants[deviceID] ?? ProjectKeySharingGrant()
        grant.allProjects = allProjects
        if !allProjects { grant.projects = [] }
        projectKeySharingGrants[deviceID] = grant
    }

    func recordProjectKeySharing(
        _ decision: ProjectKeySharingDecision, deviceID: String, projectUUID: UUID
    ) {
        var grant = projectKeySharingGrants[deviceID] ?? ProjectKeySharingGrant()
        switch decision {
        case .thisProject:
            grant.projects.insert(projectUUID)
            grant.declinedProjects.remove(projectUUID)
        case .allProjects:
            grant.allProjects = true
            grant.declinedProjects.remove(projectUUID)
        case .decline:
            grant.projects.remove(projectUUID)
            grant.declinedProjects.insert(projectUUID)
        }
        projectKeySharingGrants[deviceID] = grant
    }

    private func resolveProjectKeySharing(_ id: UUID, _ decision: ProjectKeySharingDecision?) {
        guard projectKeySharingRequest?.id == id else { return }
        projectKeySharingRequest = nil
        let continuation = projectKeySharingContinuation
        projectKeySharingContinuation = nil
        continuation?.resume(returning: decision)
    }

    /// Ask once, and wait a bounded time. Nil when another question is already open, or when the
    /// prompt timed out — neither is recorded, so a later dispatch may ask again.
    private func askProjectKeySharing(
        _ request: ProjectKeySharingRequest
    ) async -> ProjectKeySharingDecision? {
        guard projectKeySharingRequest == nil else { return nil }
        projectKeySharingRequest = request
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: Self.projectKeySharingPromptTimeout)
            guard !Task.isCancelled else { return }
            self?.resolveProjectKeySharing(request.id, nil)
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { projectKeySharingContinuation = $0 }
    }

    /// The key-supply half of `placementFacts(pin:)`. Starts from consented Macs, drops them all
    /// when this Mac cannot actually deliver the pin's keys, and — only when no host could take
    /// the dispatch as a holder or materializer without it — asks the user about one Mac that
    /// could.
    func projectKeySupplyHostIDs(
        for pin: HydrangeaMaterializationPin,
        observed: HydrangeaPlacementFacts,
        evidence: HydrangeaPinPlacementEvidence
    ) async -> Set<String> {
        let askable = projectKeySharingHostIDs(for: pin, consented: false)
        guard !askable.isEmpty, await deliverableProjectKeys(for: pin) != nil else { return [] }
        var supply = observed.keySupplyHostIDs
        guard let project = projects.first(where: { Self.hydrangeaUUID(of: $0) == pin.projectUUID })
        else { return supply }
        let descriptor = descriptor(for: project)
        let held = evidence.held

        func facts(_ keySupply: Set<String>) -> HydrangeaPlacementFacts {
            HydrangeaPlacementFacts(
                readyHostIDs: observed.readyHostIDs,
                materializeCapableHostIDs: observed.materializeCapableHostIDs,
                heldPinnedStateByHost: held, keySupplyHostIDs: keySupply,
                shardResidencyByHost: evidence.residency)
        }
        func qualified(_ keySupply: Set<String>) -> [String] {
            MeshDispatchScorer.materializerMisses(
                candidates: meshDispatchCandidates(facts: facts(keySupply)),
                project: descriptor, backend: nil, excluding: [castOriginID], pin: pin
            ).filter(\.misses.isEmpty).map(\.hostID)
        }

        guard !held.values.contains(.complete), qualified(supply).isEmpty else { return supply }
        let nowDate = Date()
        let prompts = qualified(askable).filter { hostID in
            let grant = projectKeySharingGrants[hostID]
            let key = "\(hostID)|\(pin.projectUUID.uuidString)"
            guard grant?.declinedProjects.contains(pin.projectUUID) != true,
                  grant?.allows(pin.projectUUID) != true
            else { return false }
            if let asked = projectKeySharingAskedAt[key],
               nowDate.timeIntervalSince(asked) < Self.projectKeySharingReaskInterval {
                return false
            }
            return true
        }.sorted()
        guard let hostID = prompts.first else { return supply }
        projectKeySharingAskedAt["\(hostID)|\(pin.projectUUID.uuidString)"] = nowDate
        let name = runnerPresenceByHost[hostID]?.hostName
            ?? pairedDevices.first { $0.deviceID == hostID }?.label ?? hostID
        let decision = await askProjectKeySharing(ProjectKeySharingRequest(
            id: UUID(), deviceID: hostID, deviceName: name,
            projectUUID: pin.projectUUID, projectName: project.name))
        noteNetworkActivity(kind: .projectKey, peerID: hostID, direction: .outbound, summary: "Project-key sharing prompt answered")
        meshDiag(.dispatch, "project-key sharing prompt answered",
                 detail: "\(hostID.prefix(8)): \(decision.map { "\($0)" } ?? "no answer")")
        if decision == .thisProject || decision == .allProjects { supply.insert(hostID) }
        return supply
    }

    // MARK: Origin: seal

    /// The pin's required generations, plus generation 1 when this Mac holds it: the destination's
    /// enrollment probe always reads generation 1, so a rotated project materializes cleanly only
    /// if that slot lands too. Nil when a required generation is missing here, or when any of them
    /// arrived here by delivery itself — a delivered key never leaves the Mac it was delivered to.
    func deliverableProjectKeys(
        for pin: HydrangeaMaterializationPin
    ) async -> [(generation: UInt64, bytes: Data)]? {
        guard let hydrangeaNode else { return nil }
        let uuid = pin.projectUUID
        let required = pin.requiredKeyGenerations.map(\.generation).sorted()
        let result: [(generation: UInt64, bytes: Data)]?? =
            await hydrangeaNode.durabilityRuntimeBox.withRuntime { runtime in
                guard let service = await runtime.hydrangeaService else { return nil }
                let custody = service.custody
                func owned(_ generation: UInt64) -> Data? {
                    guard (try? custody.isDeliveredKey(
                            projectUUID: uuid, generation: generation)) == false,
                          let key = custody.key(for: uuid, generation: generation)
                    else { return nil }
                    return key.bytes
                }
                var keys: [(generation: UInt64, bytes: Data)] = []
                for generation in required {
                    guard let bytes = owned(generation) else { return nil }
                    keys.append((generation, bytes))
                }
                if !required.contains(1), let bytes = owned(1) { keys.append((1, bytes)) }
                return keys
            }
        return result ?? nil
    }

    /// `HydrangeaDispatchDelegate.sealProjectKeys`: re-check consent and custody at send time,
    /// then seal each key to the destination's learned sealing key, bound to this one request.
    public func sealProjectKeys(
        for pin: HydrangeaMaterializationPin,
        to hostID: String,
        acquisitionRequestID: String
    ) async -> [WireHydrangeaSealedProjectKey] {
        guard projectKeySharingHostIDs(for: pin, consented: true).contains(hostID),
              let recipient = learnedCredentialSealingKey(for: hostID),
              let keys = await deliverableProjectKeys(for: pin)
        else { return [] }
        var sealed: [WireHydrangeaSealedProjectKey] = []
        for key in keys {
            let aad = WireHydrangeaSealedProjectKey.additionalData(
                projectUUID: pin.projectUUID, generation: key.generation,
                destinationDeviceID: hostID, sourceDeviceID: pin.sourceDeviceID,
                acquisitionRequestID: acquisitionRequestID)
            guard let box = try? SealedCredentialBox.seal(
                key.bytes, to: recipient, additionalData: aad)
            else { return [] }
            sealed.append(WireHydrangeaSealedProjectKey(
                projectUUID: pin.projectUUID, generation: key.generation, box: box))
        }
        noteNetworkActivity(kind: .projectKey, peerID: hostID, direction: .outbound, items: sealed.count, summary: "Sealed project keys for materialization")
        meshDiag(.dispatch, "sealed project keys for materialization",
                 detail: "\(hostID.prefix(8)): generations "
                    + keys.map { String($0.generation) }.joined(separator: ","))
        return sealed
    }

    // MARK: Destination: open and install

    /// Open the keys the origin sealed to this Mac for this request and install them in custody as
    /// delivered keys, before the engine needs them. Returns a user-facing failure, or nil.
    ///
    /// Every box is bound to (project, generation, this device, the authenticated sender, this
    /// acquisition ID), so a box captured from one request cannot be replayed into another, sent
    /// by a different peer, or aimed at a different Mac.
    func installDeliveredProjectKeys(
        _ source: WireHydrangeaMaterializeSource, from sourceDeviceID: String
    ) async -> String? {
        let sealed = source.sealedProjectKeys
        guard !sealed.isEmpty else { return nil }
        let pin = source.pin
        guard sealed.count <= 16,
              sealed.allSatisfy({ $0.projectUUID == pin.projectUUID && $0.generation > 0 })
        else { return "The origin sent keys that don't belong to this project." }
        guard let deviceID = localHydrangeaHostID, let hydrangeaNode else {
            return "This host has no durable Hydrangea runtime."
        }
        let requestID = source.acquisitionRequestID
        let opened: [(generation: UInt64, bytes: Data)]? = await Task.detached(
            priority: .userInitiated
        ) {
            // Keychain read, off the main actor like every other credential read.
            let provider = CredentialProvider(deviceID: deviceID)
            var keys: [(generation: UInt64, bytes: Data)] = []
            for key in sealed {
                let aad = WireHydrangeaSealedProjectKey.additionalData(
                    projectUUID: key.projectUUID, generation: key.generation,
                    destinationDeviceID: deviceID, sourceDeviceID: sourceDeviceID,
                    acquisitionRequestID: requestID)
                guard let bytes = provider.openDeliveredProjectKey(key.box, additionalData: aad)
                else { return nil }
                keys.append((key.generation, bytes))
            }
            return keys
        }.value
        guard let opened else {
            return "This host couldn't open the project key the origin sent."
        }
        let uuid = pin.projectUUID
        let failure: String?? = await hydrangeaNode.durabilityRuntimeBox.withRuntime { runtime in
            guard let service = await runtime.hydrangeaService else {
                return "This host has no durable Hydrangea runtime."
            }
            for key in opened {
                do {
                    try service.custody.installDeliveredKey(
                        HydrangeaCrypto.ProjectKey(bytes: key.bytes),
                        projectUUID: uuid, generation: key.generation)
                } catch HydrangeaKeyCustodyError.deliveredKeyConflict {
                    return "This host already holds a different key for that project."
                } catch HydrangeaKeyCustodyError.keyUnavailable {
                    return "That project's key was deleted on this host."
                } catch {
                    return "This host couldn't store the project key the origin sent."
                }
            }
            return nil
        }
        guard let failure else { return "This host has no durable Hydrangea runtime." }
        if failure == nil {
            noteNetworkActivity(kind: .projectKey, peerID: sourceDeviceID, direction: .inbound, items: opened.count, summary: "Installed delivered project keys")
            meshDiag(.dispatch, "installed delivered project keys",
                     detail: "\(sourceDeviceID.prefix(8)) → generations "
                        + opened.map { String($0.generation) }.joined(separator: ","))
            publishRunnerPresence()
        }
        return failure
    }

    static func hydrangeaUUID(of project: Project) -> UUID {
        UUID(uuidString: project.id.rawValue)
            ?? HydrangeaService.derivedUUID(fromLegacyID: project.id.rawValue)
    }
}
