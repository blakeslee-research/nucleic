import Foundation
import Testing

@testable import NucleicCore

/// The VM engine's two concurrent-guest ceilings (docs/MACOS_VM.md §10.1): macOS guests under the
/// macOS ceiling, every guest under the total. ``MacVMAdmission`` is the one place that is decided.
@Suite struct MacVMAdmissionTests {
    private static func admission(
        total: Int = 4, macOS: Int = 2, occupied: [GuestOS: Int] = [:],
        waiting: [GuestOS: Int] = [:]
    ) -> MacVMAdmission {
        MacVMAdmission(totalLimit: total, macOSLimit: macOS, occupied: occupied, waiting: waiting)
    }

    @Test func linuxGuestsNeverCountAgainstTheMacOSCeiling() {
        // Two macOS guests fill the macOS ceiling; Linux still has the rest of the total.
        let macFull = Self.admission(occupied: [.macOS: 2])
        #expect(macFull.freeSlots(for: .macOS) == 0)
        #expect(macFull.freeSlots(for: .linux) == 2)
        #expect(macFull.bindingLimit(for: .macOS) == 2)
        // Linux guests alone can fill the total, which then blocks macOS too.
        let linuxFull = Self.admission(occupied: [.linux: 4])
        #expect(linuxFull.freeSlots(for: .macOS) == 0)
        #expect(linuxFull.freeSlots(for: .linux) == 0)
        #expect(linuxFull.bindingLimit(for: .macOS) == 4)
        // Three Linux guests leave one slot, and a macOS guest may take it.
        let oneLeft = Self.admission(occupied: [.linux: 3])
        #expect(oneLeft.freeSlots(for: .macOS) == 1)
        #expect(oneLeft.freeSlots(for: .linux) == 1)
        // A total set below the macOS ceiling wins.
        #expect(Self.admission(total: 1, occupied: [:]).freeSlots(for: .macOS) == 1)
        #expect(MacVMAdmission.unavailable.hasSlot(for: .linux) == false)
    }

    @Test func evictionFreesTheCeilingThatIsActuallyFull() {
        // A macOS boot blocked by the macOS ceiling needs a macOS guest gone; a Linux one won't do.
        let macFull = Self.admission(occupied: [.macOS: 2, .linux: 2])
        #expect(macFull.evicting(.macOS, frees: .macOS))
        #expect(!macFull.evicting(.linux, frees: .macOS))
        // A Linux boot blocked by the total is freed by any guest.
        #expect(macFull.evicting(.macOS, frees: .linux))
        #expect(macFull.evicting(.linux, frees: .linux))
        // A macOS boot blocked only by the total (Linux filled it) is freed by any guest.
        let linuxFull = Self.admission(occupied: [.macOS: 1, .linux: 3])
        #expect(linuxFull.evicting(.linux, frees: .macOS))
        #expect(macFull.fullDescription.contains("macOS limits"))
        #expect(linuxFull.fullDescription == "4 VMs are already running, the most allowed at once (4).")
    }
}
