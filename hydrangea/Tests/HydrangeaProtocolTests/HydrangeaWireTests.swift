import Foundation
import Testing

@testable import HydrangeaProtocol

/// HYDRANGEA_SHARDING §8.1: the Hydrangea wire verbs round-trip through the envelope codec, and
/// every new field/bit decode-defaults so an old peer's frames still parse (legacy tolerance —
/// the WireMessageTests discipline).
@Suite("Hydrangea wire messages")
struct HydrangeaWireTests {
    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try CBORDecoder().decode(T.self, from: CBOREncoder().encode(value))
    }

    private let projectUUID = UUID(uuidString: "3D4E5F60-7182-4934-A5B6-C7D8E9F00112")!

    private var storagePresence: WireHydrangeaStoragePresence {
        WireHydrangeaStoragePresence(
            hydrangeaStorageMode: .optimize,
            hydrangeaRemainingBudgetBytes: 3 * 256 * 1_024 * 1_024,
            hydrangeaAcceptsNewPlacements: true,
            hydrangeaAlwaysOn: false)
    }

    private var head: HydrangeaHead {
        HydrangeaHead(
            key: HydrangeaStreamKey(projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: "s1"),
            manifestID: String(repeating: "a", count: 64), ownerGeneration: 3, snapshotSeq: 17,
            keyMissing: true)
    }

    @Test func cloneURLValidatorAllowsOnlyExplicitGitTransports() {
        #expect(ProjectDescriptor.validatedCloneURL("https://example.test/repo.git")
            == "https://example.test/repo.git")
        #expect(ProjectDescriptor.validatedCloneURL("ssh://git@example.test/repo.git")
            == "ssh://git@example.test/repo.git")
        #expect(ProjectDescriptor.validatedCloneURL("git://example.test/repo.git")
            == "git://example.test/repo.git")
        #expect(ProjectDescriptor.validatedCloneURL("file:///tmp/repo.git")
            == "file:///tmp/repo.git")
        #expect(ProjectDescriptor.validatedCloneURL("git@example.test:org/repo.git")
            == "git@example.test:org/repo.git")
        #expect(ProjectDescriptor.validatedCloneURL("ext::sh -c payload") == nil)
        #expect(ProjectDescriptor.validatedCloneURL("-uhoh") == nil)
        #expect(ProjectDescriptor.validatedCloneURL("ftp://example.test/repo.git") == nil)
    }

    @Test func receiverCloneURLAddsGitUserToBareScpForm() {
        #expect(ProjectDescriptor.receiverCloneURL("forge.example:team/repo.git")
            == "git@forge.example:team/repo.git")
    }

    @Test func receiverCloneURLPreservesExplicitUserAndSchemeURLs() {
        #expect(ProjectDescriptor.receiverCloneURL("alice@forge.example:team/repo.git")
            == "alice@forge.example:team/repo.git")
        #expect(ProjectDescriptor.receiverCloneURL("ssh://forge.example/team/repo.git")
            == "ssh://forge.example/team/repo.git")
        #expect(ProjectDescriptor.receiverCloneURL("ext::payload") == nil)
    }

    @Test func compressedIPv6URLIsValidButLoopbackIsNotPublishable() {
        #expect(ProjectDescriptor.validatedCloneURL("ssh://[2001:db8::1]/repo.git")
            == "ssh://[2001:db8::1]/repo.git")
        #expect(ProjectDescriptor.publishableCloneURL("ssh://[2001:db8::1]/repo.git")
            == "ssh://[2001:db8::1]/repo.git")
        #expect(ProjectDescriptor.publishableCloneURL("ssh://[::1]/repo.git") == nil)
    }

    @Test func extRemoteHelperIsRejectedOnlyAtTheHelperSchemePosition() {
        #expect(ProjectDescriptor.validatedCloneURL("EXT::payload") == nil)
        #expect(ProjectDescriptor.validatedCloneURL("forge.example:path::component")
            == "forge.example:path::component")
    }

    @Test func publishableForgeCloneURLsStripEveryCredentialSurface() {
        #expect(ProjectDescriptor.publishableCloneURL(
            "https://user:token@forge.example:8443/team/repo.git?access_token=secret#fragment")
            == "https://forge.example:8443/team/repo.git")
        #expect(ProjectDescriptor.publishableCloneURL(
            "ssh://git:password@forge.example/team/repo.git?credential=secret#fragment")
            == "ssh://forge.example/team/repo.git")
        #expect(ProjectDescriptor.publishableCloneURL(
            "git://forge.example/team/repo.git?credential=secret#fragment")
            == "git://forge.example/team/repo.git")
        #expect(ProjectDescriptor.publishableCloneURL(
            "git@forge.enterprise.test:team/repo.git?credential=secret#fragment")
            == "forge.enterprise.test:team/repo.git")
        #expect(ProjectDescriptor.publishableCloneURL(
            "user:pw@forge.enterprise.test:team/repo.git") == nil)
        #expect(ProjectDescriptor.publishableCloneURL(
            "git@forge.enterprise.test:team/repo@mirror.git") == nil)
        #expect(ProjectDescriptor.publishableCloneURL(
            "forge.enterprise.test:/srv/git/repo.git")
            == "forge.enterprise.test:/srv/git/repo.git")
        #expect(ProjectDescriptor.publishableCloneURL(
            "192.0.2.10:/srv/repo.git") == "192.0.2.10:/srv/repo.git")
        #expect(ProjectDescriptor.publishableCloneURL(
            "https://10.0.0.5/repo.git") == "https://10.0.0.5/repo.git")
        #expect(ProjectDescriptor.publishableCloneURL(
            "https://192.168.1.10/repo.git") == "https://192.168.1.10/repo.git")
        #expect(ProjectDescriptor.publishableCloneURL(
            "ssh://169.254.10.20/repo.git") == "ssh://169.254.10.20/repo.git")
        #expect(ProjectDescriptor.publishableCloneURL(
            "ssh://[2001:db8:0:0:0:0:0:1]/repo.git")
            == "ssh://[2001:db8:0:0:0:0:0:1]/repo.git")
        #expect(ProjectDescriptor.publishableCloneURL(
            "forge.example:/srv/git/repo.git") == "forge.example:/srv/git/repo.git")
        #expect(ProjectDescriptor.publishableCloneURL(
            "git@forge.example:team/repo.git") == "forge.example:team/repo.git")
        #expect(ProjectDescriptor.publishableCloneURL(
            "ssh://forge.example:2222/repo.git") == "ssh://forge.example:2222/repo.git")
    }

    @Test func publishableForgeCloneURLsRejectFileAndLocalPaths() {
        for rejected in [
            "file:///tmp/repo.git", "/tmp/repo.git", "../repo.git", "./repo.git",
            "~/repo.git", "C:repo.git", "C:\\repo.git", "\\\\server\\repo.git", "https:///repo.git",
            "https://forge.example", "https://forge.example/", "https://forge.example/%ZZ",
            "https://forge.example/repo.git\n", "host:", "localhost:/tmp/repo.git", "ext::payload",
            "127.0.0.1:/abs", "localhost.:/abs", "127.1:/abs", "2130706433:/abs",
            "0177.0.0.1:/abs", "0x7f000001:/abs", "0x7f.0.0.1:/abs",
            "0.0.0.0:/abs", "ssh://localhost/repo.git", "https://localhost/repo.git",
            "ssh://127.0.0.1/repo.git", "git://localhost:9418/repo.git",
            "ssh://localhost:2222/srv/repo.git", "ssh://[::1]/repo.git",
            "ssh://[0:0:0:0:0:0:0:1]/repo.git", "ssh://[::]/repo.git",
            "ssh://[0:0:0:0:0:0:0:0]/repo.git",
            "ssh://[::ffff:127.0.0.1]/repo.git", "ssh://[::ffff:127.255.255.254]/repo.git",
            "ssh://[::ffff:7f00:1]/repo.git",
            "ssh://[0:0:0:0:0:ffff:7f00:1]/repo.git",
            "ssh://build.localhost/repo.git", "https://LOCALHOST./repo.git",
        ] {
            #expect(ProjectDescriptor.publishableCloneURL(rejected) == nil)
        }
    }

    @Test func clientVerbsRoundTrip() throws {
        let cases: [ClientMsg] = [
            .fetchHydrangeaHeads(HydrangeaHeadsFetch(requestID: "r1", projectUUID: projectUUID)),
            .fetchHydrangeaHeads(HydrangeaHeadsFetch(requestID: "r2", projectUUID: nil)),
            .fetchHydrangeaManifests(HydrangeaBlobsFetch(
                requestID: "r3", projectUUID: projectUUID, ids: ["m1", "m2"])),
            .fetchHydrangeaShards(HydrangeaBlobsFetch(
                requestID: "r4", projectUUID: projectUUID, ids: ["s1"])),
            .hydrangeaShardAck(HydrangeaShardAck(requestID: "r4", ids: ["s1", "s2"])),
        ]
        for original in cases {
            #expect(try roundTrip(original) == original)
        }
    }

    @Test func hostRepliesRoundTrip() throws {
        let blob = Data((0..<64).map { UInt8($0) })
        let cases: [HostMsg] = [
            .hydrangeaHeads(HydrangeaHeadsReply(requestID: "r1", heads: [head])),
            .hydrangeaHeadAdvanced(head),
            .hydrangeaStorageChanged(storagePresence),
            .hydrangeaManifestData(HydrangeaBlobData(
                requestID: "r3", projectUUID: projectUUID, id: "m1", blob: blob)),
            .hydrangeaManifestUnavailable(HydrangeaBlobUnavailable(
                requestID: "r3", id: "m2", reason: .notHeld)),
            .hydrangeaShardData(HydrangeaBlobData(
                requestID: "r4", projectUUID: projectUUID, id: "s1", blob: blob)),
            .hydrangeaShardUnavailable(HydrangeaBlobUnavailable(
                requestID: "r4", id: nil, reason: .unsupportedFormat)),
        ]
        for original in cases {
            #expect(try roundTrip(original) == original)
        }
    }

    @Test func lockVerbsRoundTrip() throws {
        // HYDRANGEA_SHARDING §17.5: the lock verbs ride the same envelope codec.
        let clientCases: [ClientMsg] = [
            .hydrangeaLockAcquire(HydrangeaLockRequest(
                requestID: "l1", projectUUID: projectUUID, domainRef: "dev",
                sessionID: "sess-1", paths: ["src/a.swift", "src/b.swift"])),
            .hydrangeaLockRelease(HydrangeaLockRequest(
                requestID: "l2", projectUUID: projectUUID, domainRef: "dev",
                sessionID: "sess-1", paths: nil, requiredHeads: [head])),
        ]
        for original in clientCases {
            #expect(try roundTrip(original) == original)
        }
        let hostCases: [HostMsg] = [
            .hydrangeaLockDecision(HydrangeaLockDecisionMsg(
                requestID: "l1", projectUUID: projectUUID, domainRef: "dev",
                sessionID: "sess-1", outcome: .queued)),
            .hydrangeaLockDecision(HydrangeaLockDecisionMsg(
                requestID: "l1", projectUUID: projectUUID, domainRef: "dev",
                sessionID: "sess-1", outcome: .granted)),
            .hydrangeaLockDecision(HydrangeaLockDecisionMsg(
                requestID: "l2", projectUUID: projectUUID, domainRef: "dev",
                sessionID: "sess-1", outcome: .released)),
            .hydrangeaLockDecision(HydrangeaLockDecisionMsg(
                requestID: "l3", projectUUID: projectUUID, domainRef: "dev",
                sessionID: "sess-1", outcome: .refused)),
            .hydrangeaLockLedgerAdvanced(head),
        ]
        for original in hostCases {
            #expect(try roundTrip(original) == original)
        }
    }

    @Test func headKeyMissingDecodeDefaultsFalse() throws {
        // An old peer's head frame omits `keyMissing` — it must decode as false, not throw.
        let json = """
            {"key":{"projectUUID":"\(projectUUID.uuidString)","stream":"history"},
             "manifestID":"abc","ownerGeneration":1,"snapshotSeq":2}
            """
        let decoded = try JSONDecoder().decode(HydrangeaHead.self, from: Data(json.utf8))
        #expect(decoded.keyMissing == false)
        #expect(decoded.key.sessionID == nil)
        #expect(decoded.ownerDeviceID == nil)
        #expect(decoded.keyGeneration == nil)
    }

    @Test func writerHeadFieldsPreserveLegacyBytesAndRoundTripInBothDialects() throws {
        let legacy = LegacyHydrangeaHead(head)
        let writerHead = HydrangeaHead(
            key: HydrangeaStreamKey(projectUUID: projectUUID, stream: .history),
            manifestID: String(repeating: "b", count: 64), ownerGeneration: 4, snapshotSeq: 23,
            ownerDeviceID: "writer-device", keyGeneration: 2)

        for dialect in HydrangeaWireDialect.allCases {
            let legacyJSON = try ProtocolJSON.encode(legacy, wireDialect: dialect)
            let currentJSON = try ProtocolJSON.encode(head, wireDialect: dialect)
            #expect(currentJSON == legacyJSON)
            let decodedLegacyJSON = try ProtocolJSON.decode(
                HydrangeaHead.self, from: legacyJSON)
            #expect(decodedLegacyJSON.ownerDeviceID == nil)
            #expect(decodedLegacyJSON.keyGeneration == nil)

            let legacyCBOR = try CBOREncoder(wireDialect: dialect).encode(legacy)
            let currentCBOR = try CBOREncoder(wireDialect: dialect).encode(head)
            #expect(currentCBOR == legacyCBOR)
            let decodedLegacyCBOR = try CBORDecoder().decode(
                HydrangeaHead.self, from: legacyCBOR)
            #expect(decodedLegacyCBOR.ownerDeviceID == nil)
            #expect(decodedLegacyCBOR.keyGeneration == nil)

            let writerJSON = try ProtocolJSON.encode(writerHead, wireDialect: dialect)
            #expect(try ProtocolJSON.decode(HydrangeaHead.self, from: writerJSON) == writerHead)
            let writerObject = try #require(
                JSONSerialization.jsonObject(with: writerJSON) as? [String: Any])
            #expect(writerObject["ownerDeviceID"] as? String == "writer-device")
            #expect(writerObject["keyGeneration"] as? UInt64 == 2)

            let writerCBOR = try CBOREncoder(wireDialect: dialect).encode(writerHead)
            #expect(try CBORDecoder().decode(HydrangeaHead.self, from: writerCBOR) == writerHead)
        }
    }

    @Test func capabilityBitsDecodeDefaultFalse() throws {
        // A pre-Hydrangea host's capabilities omit `canServeHydrangea`.
        let hostJSON = """
            {"canModifyToolInput":true,"allowAlwaysScopes":[]}
            """
        let caps = try JSONDecoder().decode(WireCapabilities.self, from: Data(hostJSON.utf8))
        #expect(caps.canServeHydrangea == false)
        #expect(caps.hydrangeaStorage == nil)

        // A pre-Hydrangea client's hello omits `canMirrorHydrangea`/`alwaysOn`.
        let clientJSON = """
            {"mesh":1,"canHost":true}
            """
        let clientCaps = try JSONDecoder().decode(
            WireClientCapabilities.self, from: Data(clientJSON.utf8))
        #expect(clientCaps.canMirrorHydrangea == false)
        #expect(clientCaps.alwaysOn == false)
        #expect(clientCaps.hydrangeaStorage == nil)
    }

    @Test func storagePresenceRoundTripsInBothDialects() throws {
        for dialect in HydrangeaWireDialect.allCases {
            let cbor = try CBOREncoder(wireDialect: dialect).encode(storagePresence)
            #expect(try CBORDecoder().decode(WireHydrangeaStoragePresence.self, from: cbor)
                == storagePresence)
            let json = try ProtocolJSON.encode(storagePresence, wireDialect: dialect)
            #expect(try ProtocolJSON.decode(WireHydrangeaStoragePresence.self, from: json)
                == storagePresence)
            let text = String(decoding: json, as: UTF8.self)
            #expect(text.contains(#""hydrangeaStorageMode":"optimize""#))
            #expect(text.contains(#""hydrangeaRemainingBudgetBytes":805306368"#))
            #expect(text.contains(#""hydrangeaAcceptsNewPlacements":true"#))
            #expect(text.contains(#""hydrangeaAlwaysOn":false"#))
        }
    }

    @Test func storageChangedUsesTheSameTagAndPayloadKeyInBothDialects() throws {
        let message = HostMsg.hydrangeaStorageChanged(storagePresence)
        for dialect in HydrangeaWireDialect.allCases {
            let json = try ProtocolJSON.encode(message, wireDialect: dialect)
            let object = try #require(
                JSONSerialization.jsonObject(with: json) as? [String: Any])
            #expect(object["t"] as? String == "hydrangeaStorageChanged")
            #expect(object["hydrangeaStorage"] != nil)
            #expect(try ProtocolJSON.decode(HostMsg.self, from: json) == message)
            let cbor = try CBOREncoder(wireDialect: dialect).encode(message)
            #expect(try CBORDecoder().decode(HostMsg.self, from: cbor) == message)
        }
    }

    @Test func preStorageHostDecoderTreatsStorageChangeAsUnknown() throws {
        let message = HostMsg.hydrangeaStorageChanged(storagePresence)
        for dialect in HydrangeaWireDialect.allCases {
            let json = try ProtocolJSON.decode(
                FrozenPreStorageHostEnvelope.self,
                from: ProtocolJSON.encode(message, wireDialect: dialect))
            let cbor = try CBORDecoder().decode(
                FrozenPreStorageHostEnvelope.self,
                from: CBOREncoder(wireDialect: dialect).encode(message))
            #expect(json.message == .unknown("hydrangeaStorageChanged"))
            #expect(cbor.message == json.message)
        }
    }

    @Test func storageObservationOnlyMovesWithANonOlderLiveObservation() {
        let first = Date(timeIntervalSince1970: 1_700_000_000)
        let newer = WireHydrangeaStoragePresence(
            hydrangeaStorageMode: .all,
            hydrangeaRemainingBudgetBytes: 8 * 256 * 1_024 * 1_024,
            hydrangeaAcceptsNewPlacements: false,
            hydrangeaAlwaysOn: true)
        var observation = PeerWireObservation(
            hydrangeaStorage: storagePresence, observedAt: first)
        observation.merge(PeerWireObservation(
            hydrangeaStorage: newer, observedAt: first.addingTimeInterval(-1)))
        #expect(observation.hydrangeaStorage == storagePresence)
        observation.merge(PeerWireObservation(
            hydrangeaStorage: newer, observedAt: first.addingTimeInterval(1)))
        #expect(observation.hydrangeaStorage == newer)
    }

    /// **A peer that stops advertising storage must go dark, not stay stale.** The posture is live
    /// state, not an accumulated fact like the sticky capability dates, so a `??` fallback in the
    /// merge would pin a budget from a mode the peer has since left — and a placement planner
    /// reading that record would keep aiming shards at a Mac that no longer accepts them. The
    /// not-older guard is what keeps the clear safe: an out-of-order older handshake still cannot
    /// erase anything.
    @Test func aNewerObservationWithNoStorageClearsTheRecordedPosture() {
        let first = Date(timeIntervalSince1970: 1_700_000_000)
        var observation = PeerWireObservation(
            hydrangeaStorage: storagePresence, observedAt: first)

        // Older and silent: dropped wholesale, so the known posture survives.
        observation.merge(PeerWireObservation(observedAt: first.addingTimeInterval(-1)))
        #expect(observation.hydrangeaStorage == storagePresence)

        // Newer and silent: the peer is telling us it advertises nothing now.
        observation.merge(PeerWireObservation(observedAt: first.addingTimeInterval(1)))
        #expect(observation.hydrangeaStorage == nil)
    }

    // MARK: Retained restore roots (§10 GC) — `HydrangeaHead.retention`

    /// **The compatibility promise.** A head that says nothing about retention must serialize to
    /// exactly the bytes it did before the field existed — not "an equivalent document", the same
    /// document — because `hydrangeaHeads`/`hydrangeaHeadAdvanced` and the lock verbs'
    /// `requiredHeads` are all pinned in the ABI corpus. So the assertion here is the *absence* of
    /// the key, which is the only form of it that a fixture diff would agree with.
    @Test func nilRetentionEmitsNoKey() throws {
        let json = try ProtocolJSON.makeEncoder().encode(head)
        let text = String(decoding: json, as: UTF8.self)
        #expect(!text.contains("retention"))
        #expect(try roundTrip(head).retention == nil)
    }

    /// A head from a build that predates the field decodes as `nil` — *unknown*, which is a
    /// different claim from the empty set below and must never be collapsed into it: unknown
    /// licenses no deletion, empty does.
    @Test func absentRetentionDecodesNilNotEmpty() throws {
        let json = """
            {"key":{"projectUUID":"\(projectUUID.uuidString)","stream":"history"},
             "manifestID":"abc","ownerGeneration":1,"snapshotSeq":2,"keyMissing":false}
            """
        let decoded = try JSONDecoder().decode(HydrangeaHead.self, from: Data(json.utf8))
        #expect(decoded.retention == nil)
    }

    /// The explicit known-empty assertion — "I looked, nothing is pinned here" — survives the trip
    /// as an empty list rather than degrading to `nil`.
    @Test func explicitEmptyRetentionRoundTripsDistinctFromNil() throws {
        let key = HydrangeaStreamKey(projectUUID: projectUUID, stream: .history)
        let asserted = HydrangeaHead(
            key: key, manifestID: "m", ownerGeneration: 1, snapshotSeq: 2,
            retention: HydrangeaHeadRetention(retainedRestoreRoots: []))
        let silent = HydrangeaHead(key: key, manifestID: "m", ownerGeneration: 1, snapshotSeq: 2)
        let decoded = try roundTrip(asserted)
        #expect(decoded.retention?.v == 1)
        #expect(decoded.retention?.retainedRestoreRoots.isEmpty == true)
        // Known-empty and unknown are different heads, all the way through the codec.
        #expect(asserted != silent)
        #expect(decoded != silent)
    }

    @Test func populatedRetentionRoundTrips() throws {
        let roots = [
            HydrangeaRetainedRestoreRoot(
                manifestID: "root-a", ownerGeneration: 2, snapshotSeq: 9,
                successorCheckpointManifestID: "ckpt-1"),
            HydrangeaRetainedRestoreRoot(
                manifestID: "root-b", ownerGeneration: 3, snapshotSeq: 4,
                successorCheckpointManifestID: "ckpt-2"),
        ]
        let pinned = HydrangeaHead(
            key: HydrangeaStreamKey(projectUUID: projectUUID, stream: .worktreeSnapshot,
                                    sessionID: "s1"),
            manifestID: "m", ownerGeneration: 3, snapshotSeq: 11, keyMissing: false,
            retention: HydrangeaHeadRetention(retainedRestoreRoots: roots))
        #expect(try roundTrip(pinned) == pinned)
        // The producer's order is carried verbatim — the wire never re-sorts, so two members
        // retaining the same set gossip the same bytes only because they sorted before sending.
        #expect(try roundTrip(pinned).retention?.retainedRestoreRoots.map(\.manifestID)
            == ["root-a", "root-b"])
        // …and it rides the envelope, not just the bare struct.
        let msg = HostMsg.hydrangeaHeadAdvanced(pinned)
        #expect(try roundTrip(msg) == msg)
    }

    /// Forward tolerance: a head from a *newer* build carrying keys this one has never heard of
    /// still decodes, including keys inside the retention payload. Without this a single added
    /// field on the far side would take the whole head frame down.
    @Test func unknownRetentionKeysAreTolerated() throws {
        let json = """
            {"key":{"projectUUID":"\(projectUUID.uuidString)","stream":"history"},
             "manifestID":"abc","ownerGeneration":1,"snapshotSeq":2,"keyMissing":false,
             "someFutureHeadField":42,
             "retention":{"v":1,"someFutureRetentionField":"x","retainedRestoreRoots":[
               {"manifestID":"root-a","ownerGeneration":2,"snapshotSeq":9,
                "successorCheckpointManifestID":"ckpt-1","someFutureRootField":true}]}}
            """
        let decoded = try JSONDecoder().decode(HydrangeaHead.self, from: Data(json.utf8))
        #expect(decoded.retention?.retainedRestoreRoots.count == 1)
        #expect(decoded.retention?.retainedRestoreRoots.first?.successorCheckpointManifestID
            == "ckpt-1")
    }

    @Test func newBitsSurviveRoundTrip() throws {
        let caps = WireCapabilities(
            canModifyToolInput: false, allowAlwaysScopes: [], canServeHydrangea: true,
            hydrangeaStorage: storagePresence)
        #expect(try roundTrip(caps).canServeHydrangea == true)
        #expect(try roundTrip(caps).hydrangeaStorage == storagePresence)
        let clientCaps = WireClientCapabilities(
            canMirrorHydrangea: true, alwaysOn: true, hydrangeaStorage: storagePresence)
        let decoded = try roundTrip(clientCaps)
        #expect(decoded.canMirrorHydrangea == true)
        #expect(decoded.alwaysOn == true)
        #expect(decoded.hydrangeaStorage == storagePresence)
    }

    // MARK: - Materialization pin vocabulary

    private func pinnedHead(keyGeneration: UInt64?) -> HydrangeaPinnedHead {
        HydrangeaPinnedHead(
            projectUUID: projectUUID, stream: .history, writerDeviceID: "device-A",
            manifestID: String(repeating: "b", count: 64), ownerGeneration: 2, snapshotSeq: 9,
            keyGeneration: keyGeneration)
    }

    private func pin(keyGeneration: UInt64?) -> HydrangeaMaterializationPin {
        HydrangeaMaterializationPin(
            sourceDeviceID: "device-A", projectUUID: projectUUID,
            history: pinnedHead(keyGeneration: keyGeneration),
            rootCheckout: HydrangeaPinnedHead(
                projectUUID: projectUUID, stream: .worktreeSnapshot, writerDeviceID: "device-A",
                manifestID: String(repeating: "c", count: 64), ownerGeneration: 2, snapshotSeq: 4,
                keyGeneration: keyGeneration),
            branches: [
                HydrangeaPinnedBranch(
                    ref: "refs/heads/main",
                    tipSHA: "1111111111111111111111111111111111111111"),
                HydrangeaPinnedBranch(
                    ref: "refs/heads/feature",
                    tipSHA: "2222222222222222222222222222222222222222"),
            ],
            headBranch: "feature", headTipSHA: "2222222222222222222222222222222222222222")
    }

    @Test func materializationPinRoundTrips() throws {
        let original = pin(keyGeneration: 3)
        #expect(try roundTrip(original) == original)
        // Branch order is content, not a set: default first, checked-out second.
        #expect(try roundTrip(original).branches.map(\.ref) == ["refs/heads/main", "refs/heads/feature"])
    }

    @Test func materializationPinRoundTripsThroughJSON() throws {
        for generation: UInt64? in [nil, 1, 7] {
            let original = pin(keyGeneration: generation)
            let data = try JSONEncoder().encode(original)
            #expect(try JSONDecoder().decode(HydrangeaMaterializationPin.self, from: data) == original)
        }
    }

    /// An absent key generation means generation 1, and must stay *absent* on the wire rather than
    /// being written as an explicit null or a normalized 1 — the same omit-nil convention the rest
    /// of the Hydrangea vocabulary follows.
    @Test func pinnedHeadOmitsAbsentKeyGeneration() throws {
        let absent = pinnedHead(keyGeneration: nil)
        let json = try JSONSerialization.jsonObject(
            with: try JSONEncoder().encode(absent)) as? [String: Any]
        #expect(json?["keyGeneration"] == nil)
        #expect(try roundTrip(absent) == absent)
        #expect(try roundTrip(absent).keyGeneration == nil)

        let present = pinnedHead(keyGeneration: 1)
        let presentJSON = try JSONSerialization.jsonObject(
            with: try JSONEncoder().encode(present)) as? [String: Any]
        #expect(presentJSON?["keyGeneration"] != nil)
        // Absent and explicit-1 are different encodings that a reader normalizes the same way.
        #expect(absent != present)
        #expect(try CBOREncoder().encode(absent) != CBOREncoder().encode(present))
    }

    // MARK: - Applied-pin proof and the acquisition vocabulary (slice 3 §2.1)

    private struct LegacyHydrangeaHeadsReply: Codable {
        let requestID: String
        let heads: [HydrangeaHead]
    }

    private var appliedPin: HydrangeaAppliedProjectPin {
        HydrangeaAppliedProjectPin(
            projectID: ProjectID(rawValue: "project-local"), sourceProjectUUID: projectUUID,
            writerDeviceID: "device-A",
            historyManifestID: String(repeating: "b", count: 64),
            rootCheckoutManifestID: String(repeating: "c", count: 64))
    }

    @Test func headsReplyWithoutAppliedPinsKeepsItsLegacyBytes() throws {
        let reply = HydrangeaHeadsReply(requestID: "req-1", heads: [head])
        let legacy = LegacyHydrangeaHeadsReply(requestID: "req-1", heads: [head])
        for dialect in HydrangeaWireDialect.allCases {
            let legacyJSON = try ProtocolJSON.encode(legacy, wireDialect: dialect)
            #expect(try ProtocolJSON.encode(reply, wireDialect: dialect) == legacyJSON)
            #expect(try CBOREncoder(wireDialect: dialect).encode(reply)
                == CBOREncoder(wireDialect: dialect).encode(legacy))
            // A pre-slice-3 reply reads back with no proof rather than throwing.
            #expect(try ProtocolJSON.decode(HydrangeaHeadsReply.self, from: legacyJSON)
                .appliedProjectPins.isEmpty)
        }
    }

    @Test func headsReplyAppliedPinsRoundTripThroughTheEnvelope() throws {
        let reply = HydrangeaHeadsReply(
            requestID: "req-1", heads: [head], appliedProjectPins: [appliedPin])
        #expect(try roundTrip(reply) == reply)
        #expect(try roundTrip(HostMsg.hydrangeaHeads(reply)) == .hydrangeaHeads(reply))
        let object = try #require(
            JSONSerialization.jsonObject(with: try ProtocolJSON.encode(reply)) as? [String: Any])
        let pins = try #require(object["appliedProjectPins"] as? [[String: Any]])
        #expect(pins.count == 1)
        #expect(pins[0]["projectID"] as? String == "project-local")
        #expect(pins[0]["sourceProjectUUID"] as? String == projectUUID.uuidString)
        #expect(pins[0]["writerDeviceID"] as? String == "device-A")
        #expect(pins[0]["historyManifestID"] as? String == String(repeating: "b", count: 64))
        #expect(pins[0]["rootCheckoutManifestID"] as? String == String(repeating: "c", count: 64))
    }

    @Test func appliedProjectPinRoundTrips() throws {
        #expect(try roundTrip(appliedPin) == appliedPin)
        // Every field is required: a proof missing its root-checkout lane is not a proof.
        let partial = Data(#"{"projectID":"project-local","writerDeviceID":"device-A"}"#.utf8)
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(HydrangeaAppliedProjectPin.self, from: partial)
        }
    }

    @Test func projectAcquisitionVocabularyIsFrozenToThreeSpellings() throws {
        #expect(HydrangeaProjectAcquisition.held.rawValue == "held")
        #expect(HydrangeaProjectAcquisition.materialized.rawValue == "materialized")
        #expect(HydrangeaProjectAcquisition.cloned.rawValue == "cloned")
        for acquisition in [HydrangeaProjectAcquisition.held, .materialized, .cloned] {
            #expect(try roundTrip(acquisition) == acquisition)
            let json = try JSONEncoder().encode([acquisition])
            #expect(String(decoding: json, as: UTF8.self) == #"["\#(acquisition.rawValue)"]"#)
        }
        // A spelling this build does not know is a decode error, never a silent default.
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(
                [HydrangeaProjectAcquisition].self, from: Data(#"["borrowed"]"#.utf8))
        }
    }

    @Test func decryptableProjectKeyRoundTrips() throws {
        let key = HydrangeaDecryptableProjectKey(projectUUID: projectUUID, generation: 4)
        #expect(try roundTrip(key) == key)
        // Custody evidence is per (project, generation): neither field may be inferred.
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(
                HydrangeaDecryptableProjectKey.self, from: Data(#"{"generation":4}"#.utf8))
        }
    }

    @Test func pinnedBranchRoundTrips() throws {
        let branch = HydrangeaPinnedBranch(
            ref: "refs/heads/nucleic/keen-fox",
            tipSHA: "3333333333333333333333333333333333333333")
        #expect(try roundTrip(branch) == branch)
    }

    private enum FrozenPreStorageHostMsg: Equatable {
        case unknown(String)
    }

    private struct FrozenPreStorageHostEnvelope: Decodable {
        let message: FrozenPreStorageHostMsg

        private enum CodingKeys: String, CodingKey { case t }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            message = .unknown(try c.decode(String.self, forKey: .t))
        }
    }

    private struct LegacyHydrangeaHead: Codable {
        let key: HydrangeaStreamKey
        let manifestID: String
        let ownerGeneration: UInt64
        let snapshotSeq: UInt64
        let keyMissing: Bool
        let retention: HydrangeaHeadRetention?

        init(_ head: HydrangeaHead) {
            key = head.key
            manifestID = head.manifestID
            ownerGeneration = head.ownerGeneration
            snapshotSeq = head.snapshotSeq
            keyMissing = head.keyMissing
            retention = head.retention
        }
    }
}
