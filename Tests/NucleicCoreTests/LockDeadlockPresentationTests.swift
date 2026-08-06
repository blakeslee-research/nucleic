import Foundation
import Testing

@testable import NucleicCore

@MainActor
@Suite("File-lock deadlock presentation")
struct LockDeadlockPresentationTests {
    private func id(_ value: String) -> SessionID { SessionID(rawValue: value) }

    private func wait(_ holders: [SessionID]) -> AppStore.LockWaitInfo {
        AppStore.LockWaitInfo(
            files: ["shared.txt"],
            holders: holders.map {
                AppStore.LockWaitInfo.Holder(sessionID: $0, title: $0.rawValue)
            },
            since: Date(timeIntervalSince1970: 1_700_000_000))
    }

    @Test func everyChatInADeadlockCycleIsFlagged() {
        let a = id("a")
        let b = id("b")

        let result = AppStore.fileLockWaitCycleSessions([
            a: wait([b]),
            b: wait([a]),
        ])

        #expect(result == Set([a, b]))
    }

    @Test func aChatWaitingBehindADeadlockIsNotCalledPartOfIt() {
        let a = id("a")
        let b = id("b")
        let c = id("c")

        let result = AppStore.fileLockWaitCycleSessions([
            a: wait([b]),
            b: wait([a]),
            c: wait([a]),
        ])

        #expect(result == Set([a, b]))
    }

    @Test func everyChatInALongerCycleIsFlagged() {
        let a = id("a")
        let b = id("b")
        let c = id("c")

        let result = AppStore.fileLockWaitCycleSessions([
            a: wait([b]),
            b: wait([c]),
            c: wait([a]),
        ])

        #expect(result == Set([a, b, c]))
    }
}
