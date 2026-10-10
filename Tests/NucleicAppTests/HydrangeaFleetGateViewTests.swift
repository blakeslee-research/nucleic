import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaNode

@testable import NucleicApp
@testable import NucleicCore

/// The Mesh Viewer's Fleet gate readout: verdict, reasons and the copied text, without a window.
@Suite("Hydrangea fleet gate readout")
struct HydrangeaFleetGateViewTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func row(
        _ id: String, kind: PeerKind = .mac, channel: ReleaseChannel? = .release,
        sealed: Bool = true, regressed: Bool = false, decode: Int? = 2, retained: Bool = true
    ) -> HydrangeaFleetGateSummary.Row {
        .init(deviceID: id, kind: kind, observation: PeerWireObservation(
            canOpenSealedV2At: sealed ? now.addingTimeInterval(-86_400 * 3) : nil,
            lastAdvertisedCanOpenSealedV2: sealed && !regressed,
            canRestoreHydrangeaRetainedRootsV1At: retained ? now : nil,
            lastAdvertisedCanRestoreHydrangeaRetainedRootsV1: retained,
            maxDecodableWireDialect: decode, channel: channel, observedAt: now))
    }

    private func readout(_ rows: [HydrangeaFleetGateSummary.Row], names: [String: String] = [:])
        -> HydrangeaFleetGateReadout
    {
        HydrangeaFleetGateReadout(summary: HydrangeaFleetGateSummary(rows: rows), names: names)
    }

    @Test("a fully attested fleet passes with no reasons")
    func passes() {
        let r = readout([row("mac-1111111"), row("mac-2222222")])
        #expect(r.passes)
        #expect(r.reasons.isEmpty)
        #expect(r.plainText(host: "H", now: now).contains("Overall: PASS"))
    }

    @Test("an empty fleet is not a vacuous pass")
    func emptyFleetFails() {
        let r = readout([])
        #expect(!r.passes)
        #expect(r.reasons.count == 3)
    }

    @Test("unattested and regressed devices are named, and fail the gate")
    func namesDevices() {
        let r = readout(
            [row("mac-aaaaaaaa"), row("mac-bbbbbbbb", sealed: false), row("mac-cccccccc", regressed: true)],
            names: ["mac-bbbbbbbb": "Studio", "mac-cccccccc": "Laptop"])
        #expect(!r.passes)
        let text = r.plainText(host: "H", now: now)
        #expect(text.contains("Overall: FAIL"))
        #expect(text.contains("Studio [mac-bbbb]"))
        #expect(text.contains("Laptop [mac-cccc]"))
        #expect(text.contains("regressed"))
    }

    @Test("per-channel rows and the unknown-channel count are reported")
    func channelsAndUnknown() {
        let r = readout([row("mac-aaaaaaaa", channel: .canary), row("mac-bbbbbbbb", channel: nil)])
        #expect(r.unknownChannel == 1)
        #expect(r.gates.allSatisfy { $0.channels.map(\.scope) == ["canary"] })
        let text = r.plainText(host: "H", now: now)
        #expect(text.contains("Unknown channel: 1 device(s)"))
        #expect(text.contains("canary: pass 1/1 confirmed; oldest evidence"))
    }

    @Test("an id with no known name falls back to the id prefix")
    func unnamedFallback() {
        let r = readout([row("mac-zzzzzzzzzz", sealed: false)])
        #expect(r.reasons.joined().contains("mac-zzzz"))
    }
}
