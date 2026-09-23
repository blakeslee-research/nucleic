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

    /// The shape of a *healthy* process: the keychain read has been moved off the main thread, which
    /// is the fix — so the symbol is still in the file, on a thread that cannot stall the UI.
    private let backgroundKeychainReport = """
    Call graph:
        780 Thread_1   DispatchQueue_1: com.apple.main-thread  (serial)
        + 780 -[NSApplication run]  (in AppKit)
        +   780 mach_msg2_trap  (in libsystem_kernel.dylib)
        512 Thread_1842   DispatchQueue_44: nucleic.identity  (serial)
        + 512 AppStore.memoiseVerifiedHydrangeaIdentity()  (in nucleic-canary)
        +   498 SecItemCopyMatching  (in Security)

    Binary Images:
           0x100000000 - 0x104ffffff  nucleic-canary
    """

    @Test("A keychain read on a background thread is not a main-thread signature")
    func backgroundWorkIsNotAHang() {
        #expect(HangSignature.classify(sampleReport: backgroundKeychainReport).isEmpty)
    }

    @Test("The main thread's block stops at the next thread and at the end of the graph")
    func mainThreadBlockIsScoped() throws {
        let block = try #require(
            HangSignature.mainThreadBlock(ofSampleReport: backgroundKeychainReport))
        #expect(block.contains("-[NSApplication run]"))
        #expect(!block.contains("nucleic.identity"))
        #expect(!block.contains("SecItemCopyMatching"))
        #expect(!block.contains("Binary Images:"))
    }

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

    @Test("A report with no main-thread block classifies as nothing")
    func noMainThreadBlock() {
        let report = "Call graph:\n    300 Thread_900\n    + 300 SecItemCopyMatching  (in Security)"
        #expect(HangSignature.mainThreadBlock(ofSampleReport: report) == nil)
        #expect(HangSignature.classify(sampleReport: report).isEmpty)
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
