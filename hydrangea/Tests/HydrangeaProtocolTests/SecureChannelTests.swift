import Foundation
import Testing

@testable import HydrangeaProtocol

/// `SecureSession.seal(_:wireDialect:maxFrameSize:)`: an oversize message is refused before the
/// cipher state moves, so the connection keeps working for the next frame.
@Suite struct SecureChannelTests {
    private func establishedPair() throws -> (phone: SecureSession, host: SecureSession) {
        let host = DeviceIdentity()
        let phone = DeviceIdentity()
        let psk = PairingPayload.freshSecret()
        let initiator = NoiseSession.makeInitiator(
            identity: phone, hostStaticKey: host.staticPublicKey, psk: psk)
        let responder = NoiseSession.makeResponder(identity: host, psk: psk)
        var turn = initiator
        var other = responder
        while !initiator.isComplete || !responder.isComplete {
            _ = try other.read(try turn.write())
            swap(&turn, &other)
        }
        return (try initiator.session(), try responder.session())
    }

    @Test func anOversizeSealLeavesTheNonceUnchanged() throws {
        let (phone, host) = try establishedPair()
        let big = HostMsg.error(WireError(
            code: .backpressure, message: String(repeating: "x", count: 4096)))
        #expect(throws: WireFraming.OutboundFrameTooLarge.self) {
            try host.seal(big, maxFrameSize: 1024)
        }
        // Had the refused seal consumed a nonce, this frame would fail authentication.
        let ping = HostMsg.pong
        let opened = try phone.open(HostMsg.self, from: host.seal(ping, maxFrameSize: 1024))
        #expect(opened == ping)
    }

}
