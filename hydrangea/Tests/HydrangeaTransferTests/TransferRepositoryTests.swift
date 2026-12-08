import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore

@testable import HydrangeaTransfer

@Suite(.localGitTransport) struct TransferRepositoryTests {
    struct Fixture {
        let root: URL
        let sourceRepository: URL
        let sourceWorktree: URL
        let destinationRepository: URL
        let branch: String
        let baseSHA: String
        let tipSHA: String

        func cleanup() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    @Test func safeIdentifierRules() {
        #expect(SessionTransferImporter.isSafePathComponent("s-abc123_DEF"))
        #expect(SessionTransferImporter.isSafeOpaqueItemID("payload_1"))
        #expect(!SessionTransferImporter.isSafePathComponent("../x"))
        #expect(!SessionTransferImporter.isSafeOpaqueItemID(String(repeating: "a", count: 129)))
        #expect(SessionTransferImporter.isSafeBranch("nucleic/feature-1"))
        #expect(!SessionTransferImporter.isSafeBranch("main"))
    }
}
