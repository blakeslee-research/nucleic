import Testing

@testable import NucleicApp

@Suite("Composer send shortcuts")
struct SubmitKeyModeTests {
    @Test func returnModeSendsWithoutShiftOrWithCommand() {
        #expect(SubmitKeyMode.returnSends.sends(command: false, shift: false))
        #expect(!SubmitKeyMode.returnSends.sends(command: false, shift: true))
        #expect(SubmitKeyMode.returnSends.sends(command: true, shift: false))
        #expect(SubmitKeyMode.returnSends.sends(command: true, shift: true))
    }

    @Test func commandReturnModeRequiresCommand() {
        #expect(!SubmitKeyMode.modifierSends.sends(command: false, shift: false))
        #expect(!SubmitKeyMode.modifierSends.sends(command: false, shift: true))
        #expect(SubmitKeyMode.modifierSends.sends(command: true, shift: false))
        #expect(SubmitKeyMode.modifierSends.sends(command: true, shift: true))
    }

    @Test func shiftReturnModeRequiresShift() {
        #expect(!SubmitKeyMode.shiftReturnSends.sends(command: false, shift: false))
        #expect(SubmitKeyMode.shiftReturnSends.sends(command: false, shift: true))
        #expect(!SubmitKeyMode.shiftReturnSends.sends(command: true, shift: false))
        #expect(SubmitKeyMode.shiftReturnSends.sends(command: true, shift: true))
    }
}
