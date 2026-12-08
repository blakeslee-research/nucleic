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

    // MARK: - Materialization pin vocabulary

    // MARK: - Applied-pin proof and the acquisition vocabulary (slice 3 §2.1)

    private struct LegacyHydrangeaHeadsReply: Codable {
        let requestID: String
        let heads: [HydrangeaHead]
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
