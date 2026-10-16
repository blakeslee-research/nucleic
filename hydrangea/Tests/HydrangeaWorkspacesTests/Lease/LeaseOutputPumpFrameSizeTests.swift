import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// C5 P3's per-frame size: the channel sizes output frames to the connection's path, so a window
/// of them never passes the mux's append cap.
@Suite("Lease output pump frame size")
struct LeaseOutputPumpFrameSizeTests {
    @Test("nextFrame(maxBytes:) lowers the frame size and never raises it")
    func maxBytesLowersOnly() {
        let lease = LeaseFixtures.id(1)
        let exec = LeaseFixtures.id(2)
        var pump = LeaseOutputPump(ringCapacity: 1024, maxFrameBytes: 100)
        pump.start(leaseID: lease, execID: exec)
        pump.append(Data(repeating: 7, count: 250), to: .stdout, leaseID: lease, execID: exec)

        #expect(pump.nextFrame(maxBytes: 40)?.bytes.count == 40)
        #expect(pump.nextFrame(maxBytes: 1_000)?.bytes.count == 100)
        let last = pump.nextFrame()
        #expect(last?.bytes.count == 100)
        #expect(last?.header.offset == 140)
        #expect(pump.nextFrame(maxBytes: 40)?.bytes.count == 10)
        #expect(pump.nextFrame() == nil)
    }
}
