#if canImport(Containerization)
import Foundation
import Testing

@testable import NucleicCore
// The kernel cache's provenance helpers are module-internal to the SDK target the engine moved to
// (C1 W5 move).
@testable import HydrangeaWorkspacesDarwin

/// `ContainerEngine.ensureKernel` keys its `vmlinux-arm64` cache on the requested
/// `ProjectSandbox.kernelImage` (kernel gate G3: bumping the pin to the hydrangeaOS gate kernel must
/// refetch, not keep booting whichever kernel was cached first).
@Suite struct HydrangeaGateKernelCacheTests {
    private typealias Provenance = ContainerEngine.KernelProvenance

    private func scratchRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gate-kernel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("kernel"), withIntermediateDirectories: true)
        return root
    }

    private func seedCache(_ root: URL, contents: String, provenance: Provenance?) throws -> URL {
        let cache = root.appendingPathComponent("kernel/vmlinux-arm64")
        try Data(contents.utf8).write(to: cache)
        if let provenance { ContainerEngine.writeKernelProvenance(provenance, for: cache) }
        return cache
    }

    @Test func cacheIsCurrentOnlyForARegistryPullOfTheWantedImage() {
        let pin = "ghcr.io/o/nucleic-kernel:6.18.15-hydrangeaos26.07"
        let pulled = Provenance(source: .registry, reference: pin, digest: "sha256:1")
        let previousPin = Provenance(
            source: .registry, reference: "ghcr.io/o/nucleic-kernel:6.18.15-186", digest: nil)
        let appleCLI = Provenance(source: .appleCLI, reference: pin)
        let bundled = Provenance(source: .bundled, reference: pin)
        let unknown: Provenance? = nil
        #expect(ContainerEngine.kernelCacheIsCurrent(pulled, wanted: pin) == true)
        // A pin bump invalidates.
        #expect(ContainerEngine.kernelCacheIsCurrent(previousPin, wanted: pin) == false)
        // Offline stand-ins never count as the pinned image.
        #expect(ContainerEngine.kernelCacheIsCurrent(appleCLI, wanted: pin) == false)
        #expect(ContainerEngine.kernelCacheIsCurrent(bundled, wanted: pin) == false)
        // A pre-provenance cache has unknown origin.
        #expect(ContainerEngine.kernelCacheIsCurrent(unknown, wanted: pin) == false)
    }

    @Test func provenanceRoundTripsBesideTheCache() throws {
        let root = try scratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let p = Provenance(source: .registry, reference: "ghcr.io/o/k:1", digest: "sha256:abc")
        let cache = try seedCache(root, contents: "kernel", provenance: p)
        #expect(ContainerEngine.kernelProvenanceURL(for: cache).lastPathComponent == "vmlinux-arm64.provenance")
        #expect(ContainerEngine.readKernelProvenance(for: cache) == p)
    }

    /// A cache pulled from the wanted image is reused with no network.
    @Test func reusesACacheForTheWantedImage() async throws {
        let root = try scratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // Malformed on purpose: any pull attempt would throw, so a returned path proves reuse.
        let wanted = "no-registry-ref"
        let cache = try seedCache(
            root, contents: "pinned", provenance: .init(source: .registry, reference: wanted, digest: "d"))
        let engine = ContainerEngine(storageRoot: root)
        let url = try await engine.ensureKernel(image: wanted)
        #expect(url == cache)
        #expect(try String(contentsOf: url, encoding: .utf8) == "pinned")
    }

    /// A cache for a different image is NOT current: the engine tries the pull, and only when that
    /// fails falls back to the stale file — leaving its provenance untouched so the next launch
    /// retries the pull.
    @Test func staleCacheIsOnlyAnOfflineFallback() async throws {
        let root = try scratchRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = Provenance(source: .registry, reference: "ghcr.io/o/nucleic-kernel:old", digest: "d0")
        let cache = try seedCache(root, contents: "old-kernel", provenance: old)
        let engine = ContainerEngine(storageRoot: root)
        let url = try await engine.ensureKernel(image: "no-registry-ref")  // pull fails fast
        #expect(url == cache)
        #expect(ContainerEngine.readKernelProvenance(for: cache) == old)
        #expect(!ContainerEngine.kernelCacheIsCurrent(
            ContainerEngine.readKernelProvenance(for: cache), wanted: "no-registry-ref"))
        // The failed pull left no partial download behind the cache's back.
        #expect(try String(contentsOf: cache, encoding: .utf8) == "old-kernel")
    }
}
#endif
