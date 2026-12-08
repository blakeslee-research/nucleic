import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// HYDRANGEA_SHARDING §17.9 (ledger half): fold determinism (same chain ⇒ same table on every
/// member), compaction-snapshot equivalence, stale-generation events ignored by the fold,
/// and the append discipline (single writer, generation-fenced).
@Suite("Hydrangea lock ledger", .serialized)
struct HydrangeaLockLedgerTests {
    private let projectUUID = UUID(uuidString: "0A1B2C3D-4E5F-4671-8899-AABBCCDDEEFF")!
    private let key = try! HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0 &+ 7) }))
    private var project: HydrangeaManifest.ProjectRef { .init(uuid: projectUUID) }

    private func makeLedger(root: URL, name: String) -> (store: HydrangeaShardStore, ledger: HydrangeaLockLedger) {
        let store = HydrangeaShardStore(
            root: root.appendingPathComponent(name, isDirectory: true), keyProvider: { [key] _ in key })
        return (store, HydrangeaLockLedger(store: store, keyProvider: { [key] _ in key }))
    }

    private func tempRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-lock-ledger-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func head(_ seq: UInt64) -> HydrangeaHead {
        HydrangeaHead(
            key: HydrangeaStreamKey(projectUUID: projectUUID, stream: .history, sessionID: nil),
            manifestID: "m-\(seq)", ownerGeneration: 1, snapshotSeq: seq)
    }

    // MARK: - Pure fold

    /// A fenced release moves the path to `releasing` (blocked until the observer holds the
    /// heads); the next acquire supersedes the fence (§17.4 soundness — the authority granted
    /// it only past the fence).
    @Test func fencedReleaseBlocksUntilObservedThenAcquireClears() {
        let fence = [head(4)]
        var entries: [HydrangeaLockLedgerEntry] = [
            .init(generation: 1, event: .init(
                kind: .acquired, domainRef: "dev", sessionID: "A", deviceID: "host1",
                paths: ["x"], ledgerSeq: 1)),
            .init(generation: 1, event: .init(
                kind: .released, domainRef: "dev", sessionID: "A", deviceID: "host1",
                paths: ["x"], requiredHeads: fence, ledgerSeq: 2)),
        ]
        let published = HydrangeaLockLedger.fold(entries)
        #expect(published.domains["dev"]?.held.isEmpty == true)
        #expect(published.domains["dev"]?.releasing["x"]?.requiredHeads == fence)
        // Observation is per-device (§17.4 stage 2).
        #expect(published.observedBlockedPaths(domainRef: "dev", fenceSatisfied: { _ in false }) == ["x"])
        #expect(published.observedBlockedPaths(domainRef: "dev", fenceSatisfied: { _ in true }).isEmpty)

        entries.append(.init(generation: 1, event: .init(
            kind: .acquired, domainRef: "dev", sessionID: "B", deviceID: "host2",
            paths: ["x"], ledgerSeq: 3)))
        let reacquired = HydrangeaLockLedger.fold(entries)
        #expect(reacquired.domains["dev"]?.releasing.isEmpty == true)
        #expect(reacquired.domains["dev"]?.held["x"]?.sessionID == "B")
    }

    // MARK: - Store-backed append + fold

    /// A stale authority (lower generation than the chain head) can never append (§10).
    @Test func staleAuthorityAppendThrows() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = makeLedger(root: root, name: "owner")
        _ = try await owner.ledger.append(
            HydrangeaLockEvent(kind: .authorityChanged, deviceID: "h2"),
            project: project, ownerDeviceID: "h2", generation: 2)
        await #expect(throws: HydrangeaStoreError.self) {
            _ = try await owner.ledger.append(
                HydrangeaLockEvent(
                    kind: .acquired, domainRef: "dev", sessionID: "A", deviceID: "h1",
                    paths: ["x"]),
                project: project, ownerDeviceID: "h1", generation: 1)
        }
    }
}
