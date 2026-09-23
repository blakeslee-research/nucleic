import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// HYDRANGEA_SHARDING §6.3: the manifest's canonical CBOR encoding is deterministic and its
/// field names/order are frozen by these tests. A changed frozen hash means the wire format
/// moved — bump `v` and write a migration story, don't retune the test.
@Suite("Hydrangea manifest")
struct HydrangeaManifestTests {
    private let projectUUID = UUID(uuidString: "8A6E2D3C-1B5F-4E7A-9C0D-2F4B6A8E1C3D")!

    private func fullManifest() -> HydrangeaManifest {
        HydrangeaManifest(
            project: .init(
                uuid: projectUUID, rootCommitSHA: "aaf00d1234deadbeefcafe000111222333444555",
                normalizedRemote: "github.com/example/repo", cloneURL: "git@github.com:example/repo.git",
                localOnly: false),
            stream: .worktreeSnapshot,
            sessionID: "sess-1",
            branch: "nucleic/keen-fox",
            baseSHA: "bbbb000011112222333344445555666677778888",
            ownerDeviceID: "host-A",
            ownerGeneration: 3,
            snapshotSeq: 42,
            parentManifest: "cafe000000000000000000000000000000000000000000000000000000000001",
            branchTipSHA: "cccc000011112222333344445555666677778888",
            wtCommitSHA: "dddd000011112222333344445555666677778888",
            worktreeTreeSHA: "eeee000011112222333344445555666677778888",
            idxCommitSHA: "ffff000011112222333344445555666677778888",
            indexTreeSHA: "abab000011112222333344445555666677778888",
            indexUnavailable: false,
            payloadKind: .gitPack,
            segmentOffset: nil,
            backendSessionID: nil,
            shards: [
                .init(id: String(repeating: "0", count: 63) + "1", byteCount: 2_097_152),
                .init(id: String(repeating: "0", count: 63) + "2", byteCount: 1024),
            ],
            createdAtMs: 1_752_000_000_000)
    }

    private func minimalManifest() -> HydrangeaManifest {
        HydrangeaManifest(
            project: .init(uuid: projectUUID, localOnly: true),
            stream: .history,
            ownerDeviceID: "host-A",
            ownerGeneration: 1,
            snapshotSeq: 1,
            payloadKind: .gitPack,
            shards: [],
            createdAtMs: 1_752_000_000_000)
    }

    @Test func canonicalRoundTrip() throws {
        for manifest in [fullManifest(), minimalManifest()] {
            let bytes = try manifest.canonicalCBOR()
            let decoded = try HydrangeaManifest.decode(canonical: bytes)
            #expect(decoded == manifest)
            // Determinism: re-encoding the decoded value is byte-identical.
            #expect(try decoded.canonicalCBOR() == bytes)
        }
    }

    @Test func encodingIsDeterministicAcrossInstances() throws {
        #expect(try fullManifest().canonicalCBOR() == fullManifest().canonicalCBOR())
    }

    @Test func sealedRoundTripAndManifestID() throws {
        let key = try HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0) }))
        let crypto = HydrangeaCrypto(projectKey: key)
        let manifest = fullManifest()
        let sealed = try manifest.sealed(with: crypto)
        #expect(sealed.id == HydrangeaCrypto.blobID(sealed.ciphertext))
        #expect(try HydrangeaManifest.open(sealed.ciphertext, with: crypto) == manifest)
    }

    @Test func headDerivation() {
        let manifest = fullManifest()
        let head = manifest.head(manifestID: "abc123")
        #expect(head.key == HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: "sess-1"))
        #expect(head.manifestID == "abc123")
        #expect(head.ownerGeneration == 3)
        #expect(head.snapshotSeq == 42)
        #expect(head.keyMissing == false)
        #expect(head.ownerDeviceID == "host-A")
        #expect(head.keyGeneration == nil)
    }

    /// The frozen canonical bytes (as a SHA-256 of the encoding, which pins every field name,
    /// the sorted-key order, and the omit-nil convention). Captured on macOS; Linux must match.
    @Test func canonicalBytesAreFrozen() throws {
        let fullSHA = HydrangeaCrypto.blobID(try fullManifest().canonicalCBOR())
        let minimalSHA = HydrangeaCrypto.blobID(try minimalManifest().canonicalCBOR())
        #expect(fullSHA == HydrangeaManifestFrozen.fullManifestCanonicalSHA)
        #expect(minimalSHA == HydrangeaManifestFrozen.minimalManifestCanonicalSHA)
    }

    @Test func keyGenerationHasPinnedCanonicalBytes() throws {
        let legacyBytes = try minimalManifest().canonicalCBOR()
        var manifest = minimalManifest()
        manifest.keyGeneration = 7

        let bytes = try manifest.canonicalCBOR()
        #expect(bytes != legacyBytes)
        let decoded = try HydrangeaManifest.decode(canonical: bytes)
        #expect(decoded == manifest)
        #expect(decoded.keyGeneration.map { $0 == 7 } ?? false)
        let head = decoded.head(manifestID: String(repeating: "d", count: 64))
        #expect(head.ownerDeviceID == decoded.ownerDeviceID)
        #expect(head.keyGeneration.map { $0 == 7 } ?? false)
        let sha = HydrangeaCrypto.blobID(bytes)
        #expect(sha == HydrangeaManifestFrozen.keyGenerationManifestCanonicalSHA)
    }

    // MARK: - History segments

    private func segment(
        _ coverage: HydrangeaHistoryCoverage, index: UInt32 = 0, count: UInt32 = 1
    ) -> HydrangeaHistorySegment {
        HydrangeaHistorySegment(
            captureID: "6F2A1B4C-8D3E-4A5F-9B0C-1D2E3F405162", index: index, count: count,
            coverage: coverage)
    }

    private func segmentManifest(
        _ coverage: HydrangeaHistoryCoverage, index: UInt32 = 0, count: UInt32 = 1
    ) -> HydrangeaManifest {
        HydrangeaManifest(
            project: .init(uuid: projectUUID, localOnly: true),
            stream: .history,
            branch: "refs/heads/main",
            ownerDeviceID: "host-A",
            ownerGeneration: 1,
            snapshotSeq: 1,
            branchTipSHA: "abcd000011112222333344445555666677778888",
            payloadKind: .gitPack,
            shards: [],
            createdAtMs: 1_752_000_000_000,
            historySegment: segment(coverage, index: index, count: count))
    }

    /// A manifest that carries no segment must encode to exactly the bytes it encoded to before
    /// the field existed: adding an omit-when-nil optional is what keeps every already-stored
    /// manifest's ID stable.
    @Test func absentHistorySegmentKeepsLegacyCanonicalBytes() throws {
        #expect(
            HydrangeaCrypto.blobID(try fullManifest().canonicalCBOR())
                == HydrangeaManifestFrozen.fullManifestCanonicalSHA)
        #expect(
            HydrangeaCrypto.blobID(try minimalManifest().canonicalCBOR())
                == HydrangeaManifestFrozen.minimalManifestCanonicalSHA)
        #expect(minimalManifest().historySegment == nil)

        var explicit = minimalManifest()
        explicit.historySegment = nil
        #expect(try explicit.canonicalCBOR() == minimalManifest().canonicalCBOR())
    }

    @Test func historySegmentRoundTripsAndChangesTheEncoding() throws {
        for manifest in [
            segmentManifest(.full), segmentManifest(.selfContainedDelta, index: 2, count: 5),
        ] {
            let bytes = try manifest.canonicalCBOR()
            let decoded = try HydrangeaManifest.decode(canonical: bytes)
            #expect(decoded == manifest)
            #expect(decoded.historySegment == manifest.historySegment)
            #expect(try decoded.canonicalCBOR() == bytes)

            var stripped = manifest
            stripped.historySegment = nil
            #expect(try stripped.canonicalCBOR() != bytes)
        }
    }

    /// Coverage is a frozen wire string, not an ordinal: `full` and `selfContainedDelta` are what
    /// a receiver reads to tell a reseed from a delta, so their spellings are pinned here.
    @Test func historyCoverageWireStringsAreFrozen() throws {
        #expect(HydrangeaHistoryCoverage.full.rawValue == "full")
        #expect(HydrangeaHistoryCoverage.selfContainedDelta.rawValue == "selfContainedDelta")
        #expect(HydrangeaHistoryCoverage(rawValue: "full") == .full)
        #expect(HydrangeaHistoryCoverage(rawValue: "selfContainedDelta") == .selfContainedDelta)
        #expect(HydrangeaHistoryCoverage(rawValue: "selfcontaineddelta") == nil)
    }

    /// The two segment-bearing shapes get pinned bytes of their own, so a later field or a
    /// reordering inside `historySegment` is caught the same way the legacy shapes are.
    @Test func historySegmentHasPinnedCanonicalBytes() throws {
        let fullSHA = HydrangeaCrypto.blobID(try segmentManifest(.full).canonicalCBOR())
        let deltaSHA = HydrangeaCrypto.blobID(
            try segmentManifest(.selfContainedDelta, index: 2, count: 5).canonicalCBOR())
        #expect(fullSHA == HydrangeaManifestFrozen.fullHistorySegmentManifestCanonicalSHA)
        #expect(deltaSHA == HydrangeaManifestFrozen.deltaHistorySegmentManifestCanonicalSHA)
    }

    /// Two encoders, two instances, one byte string — the determinism the frozen hashes rely on,
    /// checked for the segment field too.
    @Test func historySegmentEncodingIsDeterministicAcrossInstances() throws {
        #expect(
            try segmentManifest(.selfContainedDelta, index: 1, count: 3).canonicalCBOR()
                == segmentManifest(.selfContainedDelta, index: 1, count: 3).canonicalCBOR())
    }

    @Test func historySegmentSurvivesSealing() throws {
        let key = try HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0) }))
        let crypto = HydrangeaCrypto(projectKey: key)
        let manifest = segmentManifest(.selfContainedDelta, index: 3, count: 4)
        let sealed = try manifest.sealed(with: crypto)
        let opened = try HydrangeaManifest.open(sealed.ciphertext, with: crypto)
        #expect(opened.historySegment == manifest.historySegment)
        #expect(opened.historySegment?.count == 4)
        #expect(opened.historySegment?.index == 3)
    }
}

enum HydrangeaManifestFrozen {
    static let fullManifestCanonicalSHA =
        "3caf4bf01a7eb0bcf3cd0335d007eb45e56a07d766982fef6d33063015f0cc13"
    static let minimalManifestCanonicalSHA =
        "aab326c8532a010dd46c769c043971a5ebb94dcbe8076cd923b02b1298dafe71"
    static let keyGenerationManifestCanonicalSHA =
        "779a454271eae348527218d36e78516675e6b3edc1128d4f6e419d21cc788805"
    static let fullHistorySegmentManifestCanonicalSHA =
        "79630441fc74ac16b93a5e77d596ff924b7414a8a048b339301897a4af004458"
    static let deltaHistorySegmentManifestCanonicalSHA =
        "5eea3c5fe5800d4fd852862483ea1f539e32c5b4fa21842ea3a445f2667a7cb9"
}
