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

    // MARK: - Descriptor breakdown (canary 1032: 1,145 descriptors, nothing said what held them)

    @Test func aPathKeepsItsFirstTwoComponentsAndNeverAFileName() {
        #expect(FileDescriptorLimit.pathPrefix("/Users/me/Library/Application Support/x/file.db") == "/Users/me")
        #expect(FileDescriptorLimit.pathPrefix("/private/var/folders/ab/T/f") == "/private/var")
        #expect(FileDescriptorLimit.pathPrefix("/dev/null") == "/dev/null")
        #expect(FileDescriptorLimit.pathPrefix("/dev") == "/dev")
        #expect(FileDescriptorLimit.pathPrefix("/") == "/")
        #expect(FileDescriptorLimit.pathPrefix("relative/path") == "(relative)")
    }

    @Test func aSampleIsEvenlySpacedAndBounded() throws {
        let items = Array(0..<1_000)
        let sample = FileDescriptorLimit.spacedSample(items, limit: 64)
        #expect(sample.count == 64)
        #expect(sample.first == 0)
        #expect(sample == sample.sorted())
        // Spread across the whole range, not the lowest 64 descriptors.
        let last = try #require(sample.last)
        #expect(last > 900)
        #expect(FileDescriptorLimit.spacedSample([1, 2, 3], limit: 64) == [1, 2, 3])
        #expect(FileDescriptorLimit.spacedSample(items, limit: 0).isEmpty)
    }

    @Test func aBreakdownCountsKindsAndNamesTheTopPrefixes() {
        let kinds: [FileDescriptorLimit.DescriptorKind] =
            Array(repeating: .vnode, count: 900) + Array(repeating: .socket, count: 40)
            + Array(repeating: .pipe, count: 180) + Array(repeating: .kqueue, count: 20)
            + Array(repeating: .other, count: 5)
        let paths =
            Array(repeating: "/Users/me/Library/a/1", count: 30)
            + Array(repeating: "/Users/me/.nucleic/b", count: 20)
            + Array(repeating: "/private/var/x/y", count: 10)
            + Array(repeating: "/tmp/z/w", count: 3)
            + Array(repeating: "/opt/q/r", count: 3)
        let breakdown = FileDescriptorLimit.DescriptorBreakdown.make(kinds: kinds, vnodePaths: paths)
        #expect(breakdown.total == 1_145)
        #expect(breakdown.vnodes == 900)
        #expect(breakdown.sampledVnodes == paths.count)
        #expect(breakdown.vnodePrefixes == [
            .init(prefix: "/Users/me", count: 50),
            .init(prefix: "/private/var", count: 10),
            // Ties break by prefix.
            .init(prefix: "/opt/q", count: 3),
        ])
        #expect(breakdown.summary
            == "fdKinds=[vnode=900 socket=40 pipe=180 kqueue=20 other=5] vnodeSampled=\(paths.count)"
            + " vnodeTop=[/Users/me:50, /private/var:10, /opt/q:3]")
    }

    @Test func aLinkTargetIsClassifiedByItsShape() {
        #expect(FileDescriptorLimit.descriptorKind(ofLinkTarget: "/var/log/x") == .vnode)
        #expect(FileDescriptorLimit.descriptorKind(ofLinkTarget: "/tmp/x (deleted)") == .vnode)
        #expect(FileDescriptorLimit.descriptorKind(ofLinkTarget: "socket:[12345]") == .socket)
        #expect(FileDescriptorLimit.descriptorKind(ofLinkTarget: "pipe:[777]") == .pipe)
        #expect(FileDescriptorLimit.descriptorKind(ofLinkTarget: "anon_inode:[eventpoll]") == .kqueue)
        #expect(FileDescriptorLimit.descriptorKind(ofLinkTarget: "anon_inode:[eventfd]") == .other)
    }

    @Test func theLiveBreakdownSeesAnOpenFileAndStaysWithinTheSampleCap() throws {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/null"))
        defer { try? handle.close() }
        let breakdown = try #require(FileDescriptorLimit.descriptorBreakdown())
        #expect(breakdown.vnodes > 0)
        #expect(breakdown.total > 0)
        #expect(breakdown.sampledVnodes <= FileDescriptorLimit.breakdownVnodeSampleLimit)
        #expect(breakdown.vnodePrefixes.count <= FileDescriptorLimit.breakdownTopPrefixes)
        #expect(breakdown.summary.hasPrefix("fdKinds=[vnode="))
    }
}
#endif
