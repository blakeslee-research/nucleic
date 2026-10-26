import XCTest
@testable import NucleicCore

final class DataRootFormatVersionTests: XCTestCase {
    private var dir: URL!
    private var marker: URL { dir.appendingPathComponent(DataRootFormatVersion.markerFileName) }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-root-format-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func readMarker() throws -> DataRootFormatVersion.Marker {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try d.decode(DataRootFormatVersion.Marker.self, from: Data(contentsOf: marker))
    }

    private func write(version: Int, build: String) throws {
        try DataRootFormatVersion.stamp(
            .init(version: version, writtenBy: build, writtenAt: Date()), to: marker)
    }

    func testAbsentMarkerIsStampedAndWritable() throws {
        let verdict = DataRootFormatVersion.resolve(
            markerURL: marker, currentVersion: 1, build: "A (1)")
        XCTAssertEqual(verdict, .writable)
        XCTAssertNil(verdict.notice)
        XCTAssertNoThrow(try verdict.requireWritable())
        let m = try readMarker()
        XCTAssertEqual(m.version, 1)
        XCTAssertEqual(m.writtenBy, "A (1)")
    }

    func testLowerMarkerIsRestamped() throws {
        try write(version: 1, build: "old (1)")
        let verdict = DataRootFormatVersion.resolve(
            markerURL: marker, currentVersion: 2, build: "new (2)")
        XCTAssertEqual(verdict, .writable)
        let m = try readMarker()
        XCTAssertEqual(m.version, 2)
        XCTAssertEqual(m.writtenBy, "new (2)")
    }

    func testEqualMarkerIsLeftUntouched() throws {
        try write(version: 1, build: "first (1)")
        let verdict = DataRootFormatVersion.resolve(
            markerURL: marker, currentVersion: 1, build: "second (2)")
        XCTAssertEqual(verdict, .writable)
        XCTAssertEqual(try readMarker().writtenBy, "first (1)")
    }

    func testHigherMarkerIsReadOnlyAndWriteAttemptThrowsTypedError() throws {
        try write(version: 5, build: "canary (9)")
        let verdict = DataRootFormatVersion.resolve(
            markerURL: marker, currentVersion: 1, build: "beta (1)")
        XCTAssertEqual(verdict, .readOnly(version: 5, writtenBy: "canary (9)"))
        XCTAssertEqual(
            verdict.notice,
            "This data was last written by a newer Nucleic (canary (9)); this build will not modify it.")
        XCTAssertThrowsError(try verdict.requireWritable()) { error in
            XCTAssertEqual(
                error as? DataRootReadOnlyError,
                DataRootReadOnlyError(foundVersion: 5, writtenBy: "canary (9)"))
        }
        // The marker is not downgraded, and reading the root still works.
        XCTAssertEqual(try readMarker().version, 5)
        let note = dir.appendingPathComponent("transcript.jsonl")
        try Data("{}\n".utf8).write(to: note)
        XCTAssertEqual(try Data(contentsOf: note), Data("{}\n".utf8))
    }

    func testCorruptMarkerIsTreatedAsAbsentWithWarning() throws {
        try Data("not json {{".utf8).write(to: marker)
        var warnings: [String] = []
        let verdict = DataRootFormatVersion.resolve(
            markerURL: marker, currentVersion: 1, build: "A (1)", warn: { warnings.append($0) })
        XCTAssertEqual(verdict, .writable)
        XCTAssertEqual(warnings.count, 1)
        XCTAssertEqual(try readMarker().version, 1)
    }

    func testConcurrentLaunchesDoNotCorruptTheMarker() throws {
        DispatchQueue.concurrentPerform(iterations: 32) { i in
            _ = DataRootFormatVersion.resolve(
                markerURL: marker, currentVersion: 1 + i % 3, build: "b\(i)", warn: { _ in })
        }
        let m = try readMarker()  // decodes: never torn
        XCTAssertTrue((1...3).contains(m.version))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(leftovers, [DataRootFormatVersion.markerFileName])
    }

    func testLaunchVerdictIsSharedAndKeepsNewerMarkerUntouched() throws {
        try write(version: 999, build: "future")
        let before = try Data(contentsOf: marker)
        let verdict = DataRootFormatVersion.verdict(forDataRoot: dir)
        XCTAssertTrue(verdict.isReadOnly)
        XCTAssertEqual(DataRootFormatVersion.verdict(forDataRoot: dir), verdict)
        XCTAssertEqual(try Data(contentsOf: marker), before)
    }

    func testRelocatedSessionsUseTheirRegisteredDataRootVerdict() {
        let sessions = dir.appendingPathComponent("relocated-sessions")
        let verdict = DataRootFormatVersion.Verdict.readOnly(version: 999, writtenBy: "future")
        DataRootFormatVersion.registerSessionsRoot(sessions, verdict: verdict)
        XCTAssertEqual(DataRootFormatVersion.verdict(
            forSessionDirectory: sessions.appendingPathComponent("chat")), verdict)
    }
}
