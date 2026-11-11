import Foundation
import Testing
@testable import NucleicApp

@Suite("Hang signature share rule")
struct HangClassifierShareTests {
    /// A synthetic main-thread block: `total` samples, with `frames` as `(count, symbol)` lines.
    private func report(total: Int, frames: [(Int, String)], extra: String = "") -> String {
        var text = "Call graph:\n    \(total) Thread_1   DispatchQueue_1: com.apple.main-thread  (serial)\n"
        for (index, frame) in frames.enumerated() {
            text += "    + " + String(repeating: " ", count: index) + "\(frame.0) \(frame.1)  (in nucleic-canary)\n"
        }
        return text + extra
    }

    @Test("One sample in 212 is not a reconcile-locks hang")
    func oneInTwoHundredTwelve() {
        let text = report(total: 212, frames: [(212, "NSApplication.run"), (1, "AppStore.reconcileLocks()")])
        #expect(HangSignature.classify(sampleReport: text).isEmpty)
    }

    @Test("784 of 784 samples under CacheDelete is cachedelete-on-main-thread")
    func cacheDelete() {
        let text = report(total: 784, frames: [
            (784, "HydrangeaService.defaultVolumeFreeBytes(at:)"),
            (784, "CacheDeleteCopyAvailableSpaceForVolume"),
        ])
        #expect(HangSignature.classify(sampleReport: text) == [.cacheDeleteOnMainThread])
    }

    @Test("Authorization under a Sparkle frame is sparkle-authorization-on-main")
    func sparkleAuthorization() {
        let text = report(total: 500, frames: [
            (500, "-[SUInstaller performInstall] (in Sparkle)"),
            (500, "AuthorizationCopyRights (in Security)"),
        ])
        #expect(HangSignature.classify(sampleReport: text) == [.sparkleAuthorizationOnMain])
    }

    @Test("Authorization with no Sparkle frame above it is not tagged")
    func authorizationWithoutSparkle() {
        let text = report(total: 500, frames: [(500, "AuthorizationCopyRights (in Security)")])
        #expect(HangSignature.classify(sampleReport: text).isEmpty)
    }

    @Test("When two signatures qualify, the larger share wins")
    func largerShareWins() {
        let text = report(total: 100, frames: [
            (30, "AppStore.reconcileLocks()"),
            (60, "SecItemCopyMatching (in Security)"),
        ])
        #expect(HangSignature.classify(sampleReport: text) == [.keychainOnMainThread])
    }

    @Test("A short report needs three samples")
    func shortReportThreshold() {
        #expect(HangSignature.classify(sampleReport: report(total: 40, frames: [(2, "reconcileLocks")])).isEmpty)
        #expect(HangSignature.classify(sampleReport: report(total: 40, frames: [(3, "reconcileLocks")]))
            == [.lockReconcile])
    }

    @Test("The saturation line yields machine-saturated only when nothing else qualifies")
    func machineSaturated() {
        let line = "Nucleic machine saturated: load 12.00 on 8 cores\n"
        let quiet = line + report(total: 100, frames: [(100, "-[NSView layout]")])
        #expect(HangSignature.classify(sampleReport: quiet) == [.machineSaturated])
        let blocked = line + report(total: 100, frames: [(100, "SecItemCopyMatching")])
        #expect(HangSignature.classify(sampleReport: blocked) == [.keychainOnMainThread])
    }

    @Test("Truncated reports do not crash")
    func truncated() {
        _ = HangSignature.classify(sampleReport: "")
        _ = HangSignature.classify(sampleReport: "Call graph:\n    784 Thread_1: Main Thread\n    + 78")
        _ = HangSignature.classify(sampleReport: "Call graph:\n    Thread_1: Main Thread\n    + SecItemCopyMatching")
        _ = HangSignature.classify(sampleReport: "Call graph:\n    784 Thread_1: Main Thread\n    + 784 CacheDeleteCopyAvail")
        #expect(HangSignature.classify(sampleReport: "Call graph:\n    784 Thread_1: Main Thread\n    + 784 CacheDeleteCopyAvail").isEmpty)
    }

    @Test("annotate writes the context header between the verdict and the report")
    func annotateWithContext() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("hang-context-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: file) }
        let body = report(total: 100, frames: [(100, "-[NSView layout]")])
        try body.write(to: file, atomically: true, encoding: .utf8)
        let context = "Nucleic hang context:\nNucleic machine saturated: load 9.00 on 4 cores\n"
        let found = HangSignature.annotate(reportAt: file, contextHeader: context)
        let rewritten = try String(contentsOf: file, encoding: .utf8)
        #expect(found == [.machineSaturated])
        #expect(rewritten.hasPrefix("Nucleic signatures: machine-saturated\nNucleic hang context:\n"))
        #expect(rewritten.hasSuffix("\n" + body))
    }
}
