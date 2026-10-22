import Foundation
import Testing

@testable import HydrangeaProtocol

#if canImport(Darwin) || canImport(Glibc)
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// These run in a process shared with every other test, so none of them ever lowers the limit.
@Suite struct FileDescriptorLimitTests {
    @Test func raiseNeverLowersTheLimit() {
        let first = FileDescriptorLimit.raiseSoftLimit()
        #expect(first.after >= first.before)
        // A request below the current soft limit is a no-op, not a lowering.
        let low = FileDescriptorLimit.raiseSoftLimit(to: 16)
        #expect(low.before >= first.after)
        #expect(low.after == low.before)
    }

    @Test func raiseStaysWithinTheHardLimit() {
        let change = FileDescriptorLimit.raiseSoftLimit()
        #expect(change.after <= change.hard)
        #expect(change.before <= change.hard)
    }

    @Test func raiseIsIdempotent() {
        let first = FileDescriptorLimit.raiseSoftLimit()
        let second = FileDescriptorLimit.raiseSoftLimit()
        #expect(second.before == first.after)
        #expect(second.after == first.after)
        #expect(second.hard == first.hard)
    }

    @Test func raiseReportsTheLiveLimit() {
        let change = FileDescriptorLimit.raiseSoftLimit()
        var live = rlimit()
        #expect(getrlimit(FileDescriptorLimit.nofileResource, &live) == 0)
        #expect(UInt64(live.rlim_cur) >= min(change.after, UInt64(Int64.max)))
    }

    @Test func raiseLogsOneSummaryLine() {
        nonisolated(unsafe) var lines: [String] = []
        let change = FileDescriptorLimit.raiseSoftLimit(log: { lines.append($0) })
        #expect(lines == [change.summary])
        #expect(change.summary.hasPrefix("fd-limit: soft "))
    }

    @Test func summaryNamesTheMoveAndTheHardLimit() {
        let moved = FileDescriptorLimit.Change(before: 256, after: 65_536, hard: UInt64.max)
        #expect(moved.summary == "fd-limit: soft 256 -> 65536 (hard unlimited)")
        let same = FileDescriptorLimit.Change(before: 1024, after: 1024, hard: 4096)
        #expect(same.summary == "fd-limit: soft 1024 (unchanged) (hard 4096)")
    }

    @Test func openDescriptorCountIsPositive() throws {
        let count = try #require(FileDescriptorLimit.openDescriptorCount())
        #expect(count > 0)
        // The test process holds at least one descriptor of its own open for the duration.
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/null"))
        defer { try? handle.close() }
        #expect(try #require(FileDescriptorLimit.openDescriptorCount()) > 0)
    }
}
#endif
