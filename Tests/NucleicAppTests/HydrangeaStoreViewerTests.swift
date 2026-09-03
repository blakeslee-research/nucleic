#if os(macOS)
import Foundation
import NucleicCore
import Testing

@testable import NucleicApp

@Suite("Hydrangea Store Viewer presentation")
@MainActor
struct HydrangeaStoreViewerTests {
    @Test func storageUsageDescribesTheCapForEachRole() {
        #expect(
            HydrangeaViewerView.storageUsageLabel(
                used: 1_024, cap: 2_048, role: .optimize
            ) == "\(HydrangeaViewerView.byteLabel(1_024)) / \(HydrangeaViewerView.byteLabel(2_048))"
        )
        #expect(
            HydrangeaViewerView.storageUsageLabel(
                used: 1_024, cap: nil, role: .all
            ) == "\(HydrangeaViewerView.byteLabel(1_024)) · no Hydrangea cap"
        )
    }

    @Test func durabilityChipTextKeepsProtectionAndReasonDistinct() {
        #expect(
            HydrangeaViewerView.durabilityChipText(.protected(holders: 3)) == "Protected"
        )
        #expect(
            HydrangeaViewerView.durabilityChipText(
                .reducedRedundancy(reason: "one holder offline")
            ) == "Reduced redundancy: one holder offline"
        )
        #expect(
            HydrangeaViewerView.durabilityChipText(.notProtected(reason: "no holder"))
                == "Not protected: no holder"
        )
    }

    @Test func graceTextOnlyEscalatesWhenStorageIsUnderPressure() {
        #expect(
            HydrangeaViewerView.graceLabel(deadline: nil, underPressure: true)
                == "May be evicted under storage pressure after holder confirmation"
        )
        #expect(HydrangeaViewerView.graceLabel(deadline: nil, underPressure: false) == nil)
        #expect(
            HydrangeaViewerView.graceLabel(
                deadline: Date().addingTimeInterval(3_600), underPressure: false
            )?.hasPrefix("Eligible for eviction ") == true
        )
    }
}
#endif
