import Foundation
import Testing
@testable import NucleicApp

@Suite("Hang signatures")
struct HangSignatureTests {
    private let keychainReport = """
    Call graph:
        562 Thread_1: Main Thread
        + 562 RootView.sessionsTab.getter  (in nucleic-canary)
        +   562 AppStore.recentCount(within:now:)  (in nucleic-canary)
        +     430 AppStore.projectionRecentRows()  (in nucleic-canary)
        +       398 SecItemCopyMatching  (in Security)
    """

    @Test("A main thread that really is in the keychain is still named, mid-report")
    func mainThreadSignatureAmongOtherThreads() {
        let report = """
        Call graph:
            300 Thread_900
            + 300 _pthread_start  (in libsystem_pthread.dylib)
            562 Thread_1842   DispatchQueue_1: com.apple.main-thread  (serial)
            + 562 AppStore.recentCount(within:now:)  (in nucleic-canary)
            +   398 SecItemCopyMatching  (in Security)
            120 Thread_2001
            + 120 reconcileLocks  (in nucleic-canary)
        """
        #expect(HangSignature.classify(sampleReport: report) == [.keychainOnMainThread])
    }

    @Test("Annotation writes the verdict on the first line and keeps the report")
    func annotationRewritesReport() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("hang-signature-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: file) }
        try keychainReport.write(to: file, atomically: true, encoding: .utf8)

        let found = HangSignature.annotate(reportAt: file)
        let rewritten = try String(contentsOf: file, encoding: .utf8)

        #expect(found == [.keychainOnMainThread])
        #expect(rewritten.hasPrefix("Nucleic signatures: keychain-on-main-thread\n\n"))
        #expect(rewritten.hasSuffix(keychainReport))
    }
}
