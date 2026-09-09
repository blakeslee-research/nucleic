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

    private let equalityReport = """
    Call graph:
        462 Thread_1: Main Thread
        + 462 AppStore.projectionPublish()  (in nucleic-canary)
        +   461 AppStore.projection.setter  (in nucleic-canary)
        +     461 specialized static NucleicProjection.__derived_struct_equals(_:_:)  (in nucleic-canary)
    """

    @Test("The 996 keychain stall is named from its sample")
    func keychainSignature() {
        #expect(HangSignature.classify(sampleReport: keychainReport) == [.keychainOnMainThread])
    }

    @Test("The 996 projection-equality stall is named from its sample")
    func equalitySignature() {
        #expect(HangSignature.classify(sampleReport: equalityReport) == [.equalityInSetter])
    }

    @Test("A report with no known shape stays unclassified")
    func unknownShape() {
        let report = "Call graph:\n    300 Thread_1: Main Thread\n    + 300 -[NSView layout]  (in AppKit)"
        #expect(HangSignature.classify(sampleReport: report).isEmpty)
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
