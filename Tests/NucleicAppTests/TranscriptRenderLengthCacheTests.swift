import Foundation
import NucleicCore
import Testing

@testable import NucleicApp

@Suite("Transcript render length cache", .serialized)
struct TranscriptRenderLengthCacheTests {

    @Test func compatibilityRequiresTheSameRenderingInputs() {
        let base = TranscriptRenderLengthContext(
            contentWidth: 700, rowsPerSegment: 6,
            showDebugLines: false, showLockEvents: true, revertEpoch: 1)
        let nearby = TranscriptRenderLengthContext(
            contentWidth: 716, rowsPerSegment: 6,
            showDebugLines: false, showLockEvents: true, revertEpoch: 1)
        let rewound = TranscriptRenderLengthContext(
            contentWidth: 700, rowsPerSegment: 6,
            showDebugLines: false, showLockEvents: true, revertEpoch: 2)

        #expect(base.isCompatible(with: nearby))
        #expect(!base.isCompatible(with: rewound))
    }
}
