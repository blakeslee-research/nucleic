import Foundation
import Testing

@testable import HydrangeaProtocol

/// A minimal async frame collector with a bounded wait — shared by the direct-path tests.
actor FrameSink {
    private var frames: [Data] = []
    func add(_ f: Data) { frames.append(f) }
    var all: [Data] { frames }

    func wait(count: Int, timeout: Duration) async -> [Data] {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if frames.count >= count { return frames }
            try? await clock.sleep(for: .milliseconds(20))
        }
        return frames
    }
}
