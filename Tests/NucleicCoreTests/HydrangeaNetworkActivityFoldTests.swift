import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaContinuity
import HydrangeaTransfer
import HydrangeaNode
@testable import NucleicCore

@Suite("Hydrangea network activity folds")
struct HydrangeaNetworkActivityFoldTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func snapshot(behind: Int, caughtUp: Int = 0, reported: Bool = true) -> HydrangeaStoreSnapshot {
        .init(projects: [], blocked: [], peers: [
            .init(deviceID: "peer", reported: reported, caughtUp: caughtUp, behind: behind)
        ])
    }

    @Test func pairingWindowDedupesSnapshotAndEventAndNeverIncludesSecret() {
        var state = HydrangeaNetworkActivityPollState()
        let window = HydrangeaPairingWindow(id: UUID(), qrString: "PRIVATE SECRET", openedAt: t0)
        let snapshot = HydrangeaServerDiagnostics(state: .running, enabledTransports: [],
            activeTransports: [], transportRows: [], pairedDevices: [], pairingWindow: window)
        #expect(state.observe(.serverDiagnosticsChanged(snapshot), at: t0).first?.summary == "Pairing window opened")
        #expect(state.observe(.pairingWindowChanged(window), at: t0).isEmpty)
        #expect(state.observe(.pairingWindowChanged(nil), at: t0).first?.state == .idle)
    }

    @Test func sanitizerDropsPathsQuotesAndLongTails() {
        let message = #"Failed to open /Users/alice/Secret Project/.git for "Top secret title": "#
            + #"permission denied; retrying via C:\temp\x "# + String(repeating: "x", count: 300)
        let summary = HydrangeaNetworkActivitySanitizer.summary(message)
        #expect(summary == "Failed to open … … for …")
        let detail = HydrangeaNetworkActivitySanitizer.detail(message)
        #expect(detail.count == HydrangeaNetworkActivitySanitizer.detailLimit)
        #expect(detail.hasPrefix("Failed to open … … for …: permission denied; retrying via … xxx"))
        #expect(detail.hasSuffix("…"))
        for secret in ["alice", "Secret", "Top secret", "temp", "/", "\\"] {
            #expect(!summary.contains(secret))
            #expect(!detail.contains(secret))
        }
        #expect(HydrangeaNetworkActivitySanitizer.summary("Peer's link can't start") == "Peer's link can't start")
        #expect(HydrangeaNetworkActivitySanitizer.detail("Opened 'Secret' ok") == "Opened … ok")
        #expect(HydrangeaNetworkActivitySanitizer.detail(#"Title "unterminated"#) == "Title …")
        #expect(HydrangeaNetworkActivitySanitizer.summary(": nothing leads") == "…")
        #expect(HydrangeaNetworkActivitySanitizer.summary(String(repeating: "a", count: 200)).count
            == HydrangeaNetworkActivitySanitizer.summaryLimit)
    }

}

