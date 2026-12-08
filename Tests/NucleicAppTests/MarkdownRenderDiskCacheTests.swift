import Foundation
import NucleicCore
import Testing

@testable import NucleicApp

@Suite("Markdown render disk cache", .serialized)
struct MarkdownRenderDiskCacheTests {

    @Test func corruptCacheFallsBackToParsing() async throws {
        let fixture = makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let markdown = "A **recoverable** message."

        MarkdownText.clearMemoryCachesForTesting()
        _ = await MarkdownText.prewarm(
            [markdown], sessionID: fixture.session, diskCache: fixture.cache)
        try Data("not a property list".utf8).write(
            to: fixture.cache.fileURL(for: fixture.session), options: .atomic)

        MarkdownText.clearMemoryCachesForTesting()
        // Model a new process: a live cache actor intentionally retains its eight most recently
        // loaded sessions and would not reread a file that changed behind its back.
        let reopenedCache = MarkdownRenderDiskCache(directory: fixture.root)
        let recovered = await MarkdownText.prewarm(
            [markdown], sessionID: fixture.session, diskCache: reopenedCache)
        #expect(recovered.diskHits == 0)
        #expect(recovered.parsed > 0)
    }

    private func makeFixture() -> (
        root: URL, cache: MarkdownRenderDiskCache, session: SessionID
    ) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("markdown-cache-tests-\(UUID().uuidString)", isDirectory: true)
        return (
            root,
            MarkdownRenderDiskCache(directory: root),
            SessionID(rawValue: "markdown-cache-test"))
    }
}
