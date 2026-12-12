import Foundation
import Testing

@testable import HydrangeaProtocol

/// OPT-0.1d: a client seals what it sends with `CBOREncoder.Options.dataAsByteString` only toward
/// a host whose Welcome announced `WireCapabilities.canReceiveByteStrings`, on that connection
/// and no other. The host is scripted at the frame level (a real Noise handshake, real sealed
/// frames, the real `SyncClient`), so what is measured is the exact frame the client put on the
/// channel. Every pairing of old and new peers is covered here or in
/// `ClientByteStringRoundTripTests` (a real `SyncHost`).
@Suite struct ClientByteStringCapabilityTests {
    typealias Link = SyncClientAuthFailureTests.Link

    // MARK: Rig

    /// Reads the client's frames, one at a time, off the host end of the pipe. A test reads from
    /// one task at a time, which is the only use of the iterator.
    final class FrameReader: @unchecked Sendable {
        private var iterator: AsyncStream<Data>.Iterator
        init(_ stream: AsyncStream<Data>) { iterator = stream.makeAsyncIterator() }
        func next() async -> Data? { await iterator.next() }
    }

    /// Counts the `.ready` events a client has yielded (one per Welcome it processed).
    final class Readies: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func note() { lock.lock(); count += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }

        func wait(for expected: Int, timeout: Duration = .seconds(10)) async -> Bool {
            let clock = ContinuousClock()
            let deadline = clock.now + timeout
            while clock.now < deadline {
                if value >= expected { return true }
                try? await clock.sleep(for: .milliseconds(5))
            }
            return value >= expected
        }
    }

    /// A connected client, a scripted host and everything the client sent before its Welcome.
    struct Rig {
        let client: SyncClient
        let hostEnd: Link
        let hostSession: SecureSession
        let reader: FrameReader
        let readies: Readies
        let dialect: HydrangeaWireDialect
        /// The first sealed frame the client sent: its `hello`, sent before any Welcome exists.
        let helloFrame: Data
        let hello: ClientMsg

        /// The next frame the client sent, and what it opened to.
        func nextClientFrame() async throws -> (frame: Data, message: ClientMsg) {
            let frame = try #require(await reader.next())
            return (frame, try hostSession.open(ClientMsg.self, from: frame))
        }

        /// Another Welcome on the same session, announcing `capabilities`.
        func sendWelcome(_ capabilities: WireCapabilities, expectingReady count: Int) async throws {
            hostEnd.send(try hostSession.seal(
                HostMsg.welcome(Self.welcome(capabilities, dialect: dialect))))
            #expect(await readies.wait(for: count))
        }

        static func welcome(_ capabilities: WireCapabilities, dialect: HydrangeaWireDialect) -> Welcome {
            Welcome(
                protocolVersion: dialect.rawValue,
                grantedScope: .control, host: HostInfo(hostID: "h", hostName: "Mac"),
                capabilities: capabilities)
        }
    }

    /// Runs a fresh client against its own scripted host (own identity: a different host each
    /// call) that answers the handshake and the hello with `welcomeCapabilities`.
    static func connect(
        welcomeCapabilities: WireCapabilities, protocolVersion: Int = SyncProtocol.version
    ) async throws -> Rig {
        let hostIdentity = DeviceIdentity()
        let (clientEnd, hostEnd) = Link.pair()
        let client = SyncClient(
            channel: clientEnd, identity: DeviceIdentity(),
            hostStaticKey: hostIdentity.staticPublicKey,
            mode: .reconnect, deviceID: "phone-1", deviceLabel: "Phone",
            protocolVersion: protocolVersion)
        let readies = Readies()
        let events = await client.start()
        Task {
            for await event in events { if case .ready = event { readies.note() } }
        }

        let reader = FrameReader(hostEnd.frames())
        _ = await reader.next()  // the plaintext preamble
        let driver = NoiseSession.makeResponder(identity: hostIdentity, psk: nil)
        while !driver.isComplete {
            if driver.isMyTurnToWrite {
                hostEnd.send(try driver.write())
            } else {
                let frame = try #require(await reader.next())
                _ = try driver.read(frame)
            }
        }
        let session = try driver.session()
        let helloFrame = try #require(await reader.next())
        let hello = try session.open(ClientMsg.self, from: helloFrame)
        guard case .hello = hello else {
            Issue.record("the first sealed frame was not a hello")
            throw CancellationError()
        }
        let dialect = HydrangeaWireDialect(protocolVersion: protocolVersion)!
        hostEnd.send(try session.seal(HostMsg.welcome(
            Rig.welcome(welcomeCapabilities, dialect: dialect))))
        #expect(await readies.wait(for: 1))
        return Rig(
            client: client, hostEnd: hostEnd, hostSession: session, reader: reader,
            readies: readies, dialect: dialect, helloFrame: helloFrame, hello: hello)
    }

    /// The public initialiser has no parameter for the bit; the `package` setter is how a test
    /// (like `ConnectionHandler`) turns it on.
    static let newHost: WireCapabilities = {
        var capabilities = WireCapabilities(canModifyToolInput: true, allowAlwaysScopes: [])
        capabilities.canReceiveByteStrings = true
        return capabilities
    }()
    /// A Welcome as a host that predates the bit sends it: the field is simply not there.
    static let oldHost = WireCapabilities(canModifyToolInput: true, allowAlwaysScopes: [])

    // MARK: Messages and sizes

    /// `size` pseudo-random bytes (so every byte value occurs, and an integer array spends two
    /// bytes on most of them).
    static func noise(_ size: Int, seed: UInt64 = 0x9E37_79B9_7F4A_7C15) -> Data {
        var state = seed
        return Data((0..<size).map { _ in
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return UInt8(truncatingIfNeeded: state >> 24)
        })
    }

    static func chunk(_ size: Int = TransferChunk.maxDataBytes) -> ClientMsg {
        .transferChunk(TransferChunk(
            transferID: "transfer-1", kind: .backendPayload, chunkIndex: 0, chunkCount: 1,
            sha256: String(repeating: "ab", count: 32), data: noise(size), itemID: "native"))
    }

    static func bridgeData(_ size: Int) -> ClientMsg {
        .bridgeData(BridgeData(streamID: 7, bytes: noise(size, seed: 0xDEAD_BEEF_CAFE_F00D)))
    }

    /// What `message` seals to under `options`: the plaintext plus the AEAD tag.
    static func sealedSize(
        _ message: ClientMsg, _ options: CBOREncoder.Options, dialect: HydrangeaWireDialect
    ) throws -> Int {
        try CBOREncoder(wireDialect: dialect, options: options).encode(message).count
            + SecureSession.aeadTagBytes
    }

    // MARK: new client, new host

    @Test(arguments: [SyncProtocol.legacyVersion, SyncProtocol.version])
    func aClientSendsByteStringsOnlyToAHostThatAnnouncesIt(protocolVersion: Int) async throws {
        let rig = try await Self.connect(
            welcomeCapabilities: Self.newHost, protocolVersion: protocolVersion)
        let expectedCompact = try Self.sealedSize(
            Self.chunk(), .dataAsByteString, dialect: rig.dialect)
        let expectedArray = try Self.sealedSize(Self.chunk(), [], dialect: rig.dialect)

        let original = Self.chunk()
        #expect(await rig.client.send(original) == .sent)
        let (frame, received) = try await rig.nextClientFrame()
        // The host's decoder reads it back whole, and the frame is the compact one: one byte per
        // byte, not `Data`'s integer array (about 1.9 times as large).
        #expect(received == original)
        #expect(frame.count == expectedCompact)
        #expect(frame.count < expectedArray * 6 / 10)
        // The relay transport's message cap is `WireFraming.maxFrameSize + 64`; a 2 MiB chunk is
        // far under it in either form.
        #expect(frame.count <= WireFraming.maxFrameSize + 64)

        // `BridgeData` is the other Data-carrying client verb.
        let bridge = Self.bridgeData(64 * 1024)
        #expect(await rig.client.send(bridge) == .sent)
        let (bridgeFrame, bridgeReceived) = try await rig.nextClientFrame()
        #expect(bridgeReceived == bridge)
        #expect(bridgeFrame.count == (try Self.sealedSize(bridge, .dataAsByteString, dialect: rig.dialect)))
    }

    @Test func theHelloIsSealedBeforeAnyWelcomeAndInTheFormEveryHostDecodes() async throws {
        // Even toward a host that goes on to announce the bit: the hello leaves before the client
        // has seen any Welcome, so it is the integer-array form. It is the only message sent
        // before the Welcome: `helloWelcome()` sends it, then reads exactly one frame.
        let rig = try await Self.connect(welcomeCapabilities: Self.newHost)
        let asArray = try Self.sealedSize(rig.hello, [], dialect: rig.dialect)
        let asBytes = try Self.sealedSize(rig.hello, .dataAsByteString, dialect: rig.dialect)
        #expect(asArray != asBytes, "the hello must carry bytes, or this test proves nothing")
        #expect(rig.helloFrame.count == asArray)
    }

    // MARK: new client, old host

    @Test func anOldHostWelcomeKeepsIntegerArrays() async throws {
        let rig = try await Self.connect(welcomeCapabilities: Self.oldHost)
        #expect(Self.oldHost.canReceiveByteStrings == false)
        let asArray = try Self.sealedSize(rig.hello, [], dialect: rig.dialect)
        #expect(rig.helloFrame.count == asArray)

        let original = Self.chunk()
        #expect(await rig.client.send(original) == .sent)
        let (frame, received) = try await rig.nextClientFrame()
        #expect(received == original)
        #expect(frame.count == (try Self.sealedSize(original, [], dialect: rig.dialect)))
        #expect(frame.count > TransferChunk.maxDataBytes * 18 / 10)

        let bridge = Self.bridgeData(64 * 1024)
        #expect(await rig.client.send(bridge) == .sent)
        let (bridgeFrame, bridgeReceived) = try await rig.nextClientFrame()
        #expect(bridgeReceived == bridge)
        #expect(bridgeFrame.count == (try Self.sealedSize(bridge, [], dialect: rig.dialect)))
        // Every message after the Welcome, not only the first.
        #expect(await rig.client.send(original) == .sent)
        let (again, _) = try await rig.nextClientFrame()
        #expect(again.count == frame.count)
    }

    // MARK: per connection

    @Test func theAnnouncementIsPerConnectionAndNeverRemembered() async throws {
        // A device that was connected to a new host dials an old one (the app builds a new client
        // for every dial). The new connection starts from integer arrays and learns only its
        // own host's answer.
        let first = try await Self.connect(welcomeCapabilities: Self.newHost)
        #expect(await first.client.send(Self.chunk(4096)) == .sent)
        let (firstFrame, _) = try await first.nextClientFrame()
        #expect(firstFrame.count == (try Self.sealedSize(Self.chunk(4096), .dataAsByteString, dialect: first.dialect)))
        await first.client.disconnect()

        let second = try await Self.connect(welcomeCapabilities: Self.oldHost)
        #expect(second.helloFrame.count == (try Self.sealedSize(second.hello, [], dialect: second.dialect)))
        #expect(await second.client.send(Self.chunk(4096)) == .sent)
        let (secondFrame, received) = try await second.nextClientFrame()
        #expect(received == Self.chunk(4096))
        #expect(secondFrame.count == (try Self.sealedSize(Self.chunk(4096), [], dialect: second.dialect)))
        #expect(secondFrame.count > firstFrame.count)

        // And the other way round: an old host, then a new one.
        await second.client.disconnect()
        let third = try await Self.connect(welcomeCapabilities: Self.newHost)
        #expect(await third.client.send(Self.chunk(4096)) == .sent)
        let (thirdFrame, _) = try await third.nextClientFrame()
        #expect(thirdFrame.count == firstFrame.count)
    }

    @Test func aLaterWelcomeOnTheSameSessionReplacesTheAnnouncement() async throws {
        // Whatever the latest Welcome on this connection says is what the host reads; a Welcome
        // without the bit takes it back (the flag is a statement about this connection only).
        let rig = try await Self.connect(welcomeCapabilities: Self.newHost)
        let compact = try Self.sealedSize(Self.chunk(4096), .dataAsByteString, dialect: rig.dialect)
        let array = try Self.sealedSize(Self.chunk(4096), [], dialect: rig.dialect)

        #expect(await rig.client.send(Self.chunk(4096)) == .sent)
        #expect(try await rig.nextClientFrame().frame.count == compact)

        try await rig.sendWelcome(Self.oldHost, expectingReady: 2)
        #expect(await rig.client.send(Self.chunk(4096)) == .sent)
        #expect(try await rig.nextClientFrame().frame.count == array)

        try await rig.sendWelcome(Self.newHost, expectingReady: 3)
        #expect(await rig.client.send(Self.chunk(4096)) == .sent)
        #expect(try await rig.nextClientFrame().frame.count == compact)
    }

    // MARK: the one size check

    @Test func aFrameOverTheCapIsRefusedBeforeItIsSealedAndLaterFramesStillOpen() async throws {
        let rig = try await Self.connect(welcomeCapabilities: Self.newHost)
        // One byte string longer than the frame cap: the check runs before encryption, so the
        // send nonce does not advance and the next message opens on the host.
        let tooBig = Self.bridgeData(WireFraming.maxFrameSize + 1)
        #expect(await rig.client.send(tooBig) == .refused)

        let small = Self.bridgeData(1024)
        #expect(await rig.client.send(small) == .sent)
        let (frame, received) = try await rig.nextClientFrame()
        #expect(received == small)
        #expect(frame.count == (try Self.sealedSize(small, .dataAsByteString, dialect: rig.dialect)))
        // The refusal is logged once, by kind and reason, never with content.
        let line = await rig.client.lastRefusalLine
        #expect(line?.contains("bridgeData") == true)
    }

    /// A follow-up to a chat carrying one attachment of `size` bytes, each byte at least 24 so the
    /// integer-array form spends exactly two bytes on it (the compact form one).
    static func attachmentInput(_ size: Int) -> ClientMsg {
        .sendInput(
            SessionID(rawValue: "session-1"),
            AgentInput(text: "see attached", attachments: [
                WireAttachment(filename: "photo.heic", data: Data(repeating: 0xAB, count: size))
            ]))
    }

    @Test func aMessageOverTheCapInIntegerArrayFormTowardAnOldHostIsRefusedBeforeSealing() async throws {
        // The shape of the app's attachment budget (12 MiB) against an old host: the byte string
        // would be about 9 MiB, the integer array about 18 MiB, over the 16 MiB frame cap.
        let rig = try await Self.connect(welcomeCapabilities: Self.oldHost)
        let size = 9 * 1024 * 1024
        let tooBig = Self.attachmentInput(size)
        #expect(try Self.sealedSize(tooBig, .dataAsByteString, dialect: rig.dialect)
            < WireFraming.maxFrameSize, "the compact form would have fit: only the old host's form is over")
        #expect(await rig.client.send(tooBig) == .refused)

        // Nothing was sealed: the send nonce did not move, so the next message opens on the host
        // (a sealed and dropped frame would leave every later frame undecryptable).
        let small = Self.attachmentInput(1024)
        #expect(await rig.client.send(small) == .sent)
        let (frame, received) = try await rig.nextClientFrame()
        #expect(received == small)
        #expect(frame.count == (try Self.sealedSize(small, [], dialect: rig.dialect)))
        // The connection stayed up: a refused message is a local refusal, not a closed channel.
        #expect(await rig.client.send(.ping) == .sent)
        #expect(try await rig.nextClientFrame().message == .ping)
        // Logged by kind and reason, never with content.
        let line = await rig.client.lastRefusalLine
        #expect(line?.contains("sendInput") == true)
        #expect(await rig.client.refusalLineCount == 1)
    }

    @Test func aMessageJustUnderTheCapInIntegerArrayFormTowardAnOldHostStillGoesThrough() async throws {
        let rig = try await Self.connect(welcomeCapabilities: Self.oldHost)
        // Two bytes per attachment byte plus a fixed envelope: measure the envelope on a message
        // of the same shape (its array header is five bytes from 65,536 elements on, as at the
        // cap), then size the attachment to the largest the cap admits. The envelope is odd, so
        // that frame is one byte under the cap; one more attachment byte is one byte over it.
        let probe = 70_000
        let envelope = try Self.sealedSize(Self.attachmentInput(probe), [], dialect: rig.dialect) - 2 * probe
        let fits = (WireFraming.maxFrameSize - envelope) / 2
        let sealed = envelope + 2 * fits
        #expect(sealed == WireFraming.maxFrameSize - 1)

        #expect(await rig.client.send(Self.attachmentInput(fits)) == .sent)
        let frame = try #require(await rig.reader.next())
        #expect(frame.count == sealed)
        #expect(await rig.client.send(Self.attachmentInput(fits + 1)) == .refused)
    }

    // MARK: measurement

    /// Bytes on the wire and encode time of one 2 MiB chunk, integer array against byte string.
    /// The time is printed, never asserted (the machine is shared and loaded): the sizes are.
    @Test func measureATwoMiBChunkIntegerArrayAgainstByteString() throws {
        let message = Self.chunk()
        func measure(_ options: CBOREncoder.Options) throws -> (bytes: Int, seconds: Double) {
            var best = Double.infinity
            var bytes = 0
            for _ in 0..<5 {
                let start = ContinuousClock.now
                bytes = try CBOREncoder(wireDialect: .v2, options: options).encode(message).count
                let elapsed = start.duration(to: .now)
                best = min(best, Double(elapsed.components.seconds)
                    + Double(elapsed.components.attoseconds) / 1e18)
            }
            return (bytes, best)
        }
        let array = try measure([])
        let compact = try measure(.dataAsByteString)
        print("OPT-0.1d measurement: 2 MiB TransferChunk plaintext, integer array \(array.bytes) bytes "
            + "encode \(array.seconds * 1000) ms (best of 5); byte string \(compact.bytes) bytes "
            + "encode \(compact.seconds * 1000) ms (best of 5)")
        #expect(compact.bytes < TransferChunk.maxDataBytes + 1024)
        #expect(array.bytes > compact.bytes * 18 / 10)
    }

    // MARK: the field itself

    /// The top-level keys of `value` as encoded by the real encoder.
    private func keys<T: Encodable>(of value: T) throws -> [String] {
        let bytes = [UInt8](try CBOREncoder().encode(value))
        guard case .map(let pairs) = try CBORValue.parse(bytes) else { return [] }
        return pairs.compactMap { if case .text(let key) = $0.0 { return key } else { return nil } }
    }

    @Test func theFieldIsOmittedWhenFalseAndPresentWhenTrue() throws {
        #expect(!(try keys(of: Self.oldHost)).contains("canReceiveByteStrings"))
        #expect(try keys(of: Self.newHost).contains("canReceiveByteStrings"))
        // The public initialiser starts every value at false: it has no parameter that could
        // announce the bit (the only way to set it is the `package` setter).
        #expect(WireCapabilities(canModifyToolInput: false, allowAlwaysScopes: []).canReceiveByteStrings == false)
        #expect(WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canBridge: true).canReceiveByteStrings == false)
    }

    @Test func aWelcomeWithoutTheKeyDecodesAsFalseAndTheKeyRoundTrips() throws {
        let old = try CBOREncoder().encode(Self.oldHost)
        #expect(try CBORDecoder().decode(WireCapabilities.self, from: old).canReceiveByteStrings == false)
        let new = try CBOREncoder().encode(Self.newHost)
        let decoded = try CBORDecoder().decode(WireCapabilities.self, from: new)
        #expect(decoded.canReceiveByteStrings)
        #expect(decoded == Self.newHost)
        // Only that one key differs between the two encodings.
        #expect(Set(try keys(of: Self.newHost)).subtracting(try keys(of: Self.oldHost)) == ["canReceiveByteStrings"])
        // Both through the whole Welcome, as the client reads it.
        let dialect = HydrangeaWireDialect.v2
        for caps in [Self.oldHost, Self.newHost] {
            let bytes = try CBOREncoder(wireDialect: dialect)
                .encode(HostMsg.welcome(Rig.welcome(caps, dialect: dialect)))
            guard case .welcome(let welcome) = try CBORDecoder().decode(HostMsg.self, from: bytes) else {
                Issue.record("not a welcome"); return
            }
            #expect(welcome.capabilities.canReceiveByteStrings == caps.canReceiveByteStrings)
        }
    }
}
