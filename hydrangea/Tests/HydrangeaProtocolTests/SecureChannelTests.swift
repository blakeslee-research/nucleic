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

    @Test func theCheckedSealMatchesThePlainSealWithinTheCap() throws {
        let (phone, host) = try establishedPair()
        let message = HostMsg.error(WireError(code: .backpressure, message: "fits"))
        let frame = try host.seal(message, maxFrameSize: WireFraming.maxFrameSize)
        #expect(try phone.open(HostMsg.self, from: frame) == message)
        // The size the guard checks is the size on the wire: plaintext plus the 16-byte tag.
        let plaintext = try CBOREncoder().encode(message)
        #expect(frame.count == plaintext.count + 16)
        #expect(throws: WireFraming.OutboundFrameTooLarge(
            kind: "", size: frame.count, limit: frame.count - 1)) {
            try host.seal(message, maxFrameSize: frame.count - 1)
        }
        #expect(try phone.open(
            HostMsg.self, from: host.seal(message, maxFrameSize: frame.count)) == message)
    }
}
