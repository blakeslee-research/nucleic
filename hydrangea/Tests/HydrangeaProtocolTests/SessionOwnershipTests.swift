import Foundation
import Testing

@testable import HydrangeaProtocol

@Suite struct SessionOwnershipTests {
    @Test func baselineIsGenerationOne() {
        let stamp = SessionOwnership.baseline(ownerDeviceID: "mac-a")
        #expect(stamp == SessionOwnership(ownerDeviceID: "mac-a", generation: 1))
    }

    @Test func claimAdvancesTheGenerationByOne() {
        let current = SessionOwnership(ownerDeviceID: "mac-a", generation: 4)
        let claim = SessionOwnership.claim(by: "mac-b", over: current)
        #expect(claim == SessionOwnership(ownerDeviceID: "mac-b", generation: 5))
        #expect(claim.outranks(current))
        #expect(!current.outranks(claim))
    }

    @Test func higherGenerationWinsRegardlessOfDeviceID() {
        let low = SessionOwnership(ownerDeviceID: "aaa", generation: 2)
        let high = SessionOwnership(ownerDeviceID: "zzz", generation: 3)
        #expect(high.outranks(low))
        #expect(!low.outranks(high))
    }

    @Test func equalGenerationTieGoesToTheLowerDeviceID() {
        let a = SessionOwnership(ownerDeviceID: "aaa", generation: 3)
        let b = SessionOwnership(ownerDeviceID: "bbb", generation: 3)
        #expect(a.outranks(b))
        #expect(!b.outranks(a))
    }

    @Test func aStampNeverOutranksItself() {
        let stamp = SessionOwnership(ownerDeviceID: "mac-a", generation: 7)
        #expect(!stamp.outranks(stamp))
    }

    @Test func codableRoundTrip() throws {
        let stamp = SessionOwnership(ownerDeviceID: "mac-a", generation: 9)
        let data = try JSONEncoder().encode(stamp)
        #expect(try JSONDecoder().decode(SessionOwnership.self, from: data) == stamp)
    }

    private func summary(ownership: SessionOwnership?) -> SessionSummary {
        SessionSummary(
            sessionID: SessionID(rawValue: "session-1"), projectID: "project-1",
            projectName: "Project", backend: .claudeCode, status: .awaitingInput, title: "t",
            branch: "b", lastSeq: 3, diffStat: nil,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000), ownership: ownership)
    }

    @Test func summaryCarriesTheStampAndKeepsItThroughARestatus() throws {
        let stamp = SessionOwnership(ownerDeviceID: "mac-a", generation: 2)
        let data = try JSONEncoder().encode(summary(ownership: stamp))
        let decoded = try JSONDecoder().decode(SessionSummary.self, from: data)
        #expect(decoded.ownership == stamp)
        #expect(decoded.withStatus(.running).ownership == stamp)
    }

    @Test func summaryWithoutAStampIsAPreFenceHost() throws {
        let data = try JSONEncoder().encode(summary(ownership: nil))
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(!json.contains("ownership"))
        #expect(try JSONDecoder().decode(SessionSummary.self, from: data).ownership == nil)
    }
}
