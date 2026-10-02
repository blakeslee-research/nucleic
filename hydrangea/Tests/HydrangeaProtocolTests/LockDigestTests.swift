import Testing
@testable import HydrangeaProtocol

/// The digest is what keeps a supervising turn's lock trail from becoming the whole card: it
/// folds each path's lifecycle to where it ended up and writes a shared directory once.
struct LockDigestTests {
    /// Locks taken one after another with nothing between them are one line; a change of state
    /// ends the run, and a path repeated within a run is listed once.
    @Test func uninterruptedSameStateRunsMergeIntoOneLock() {
        let merged = LockDigest.mergingRuns([
            NoteLock(state: .acquired, paths: ["a.swift"]),
            NoteLock(state: .acquired, paths: ["b.swift", "a.swift"]),
            NoteLock(state: .acquired, paths: ["c.swift"]),
            NoteLock(state: .released, paths: ["a.swift"]),
            NoteLock(state: .acquired, paths: ["d.swift"]),
        ])
        #expect(merged == [
            NoteLock(state: .acquired, paths: ["a.swift", "b.swift", "c.swift"]),
            NoteLock(state: .released, paths: ["a.swift"]),
            NoteLock(state: .acquired, paths: ["d.swift"]),
        ])
    }

    /// The three transitions of one edited file are one path, not three rows — and the state
    /// shown is the last one, so a released lock doesn't still read as held.
    @Test func lifecycleFoldsToTheLatestStatePerPath() {
        let digest = LockDigest([
            NoteLock(state: .waiting, paths: ["Sources/App.swift"]),
            NoteLock(state: .acquired, paths: ["Sources/App.swift"]),
            NoteLock(state: .released, paths: ["Sources/App.swift"]),
        ])
        #expect(digest.pathCount == 1)
        #expect(digest.entries == [LockDigest.Entry(path: "Sources/App.swift", state: .released)])
        #expect(digest.headline == "1 file released")
        #expect(digest.dominantState == .released)
    }

    /// Paths keep first-seen order (the order the session touched them), while the counts and the
    /// headline read in lifecycle order: what's blocked, then held, then given back.
    @Test func headlineCountsEachStateInLifecycleOrder() {
        let digest = LockDigest([
            NoteLock(state: .acquired, paths: ["a.swift", "b.swift", "c.swift"]),
            NoteLock(state: .released, paths: ["a.swift"]),
            NoteLock(state: .waiting, paths: ["d.swift"]),
        ])
        #expect(digest.entries.map(\.path) == ["a.swift", "b.swift", "c.swift", "d.swift"])
        #expect(digest.count(.waiting) == 1)
        #expect(digest.count(.acquired) == 2)
        #expect(digest.count(.released) == 1)
        #expect(digest.headline == "1 file waiting · 2 held · 1 released")
        // A queued path is what the session is stuck on, so it wins the collapsed glyph.
        #expect(digest.dominantState == .waiting)
    }

    /// The expanded body writes `Sources/RunnerCore` once with its basenames beside it, instead of
    /// repeating the prefix on every line — the whole point of the reformat.
    @Test func sectionsGroupPathsByDirectory() throws {
        let digest = LockDigest([NoteLock(state: .acquired, paths: [
            "README.md",
            "Sources/RunnerCore/Version.swift",
            "Sources/RunnerCore/Config.swift",
            "Sources/RunnerHost/VMStore.swift",
        ])])
        let section = try #require(digest.sections.first)
        #expect(digest.sections.count == 1)
        #expect(section.state == .acquired)
        #expect(section.count == 4)
        // Root-level files sort first; directories and their files are both sorted.
        #expect(section.directories.map(\.directory) == ["", "Sources/RunnerCore", "Sources/RunnerHost"])
        #expect(section.directories[1].files == ["Config.swift", "Version.swift"])
        // A directory holding one file collapses back to a single path line.
        #expect(section.directories[0].singlePath == "README.md")
        #expect(section.directories[1].singlePath == nil)
        #expect(section.directories[2].singlePath == "Sources/RunnerHost/VMStore.swift")
    }

    /// Mixed states split into their own sections, in lifecycle order, so the reader can tell
    /// what's still held from what's already been given back.
    @Test func sectionsSplitByStateInLifecycleOrder() {
        let digest = LockDigest([
            NoteLock(state: .acquired, paths: ["docs/setup.md", "docs/security.md"]),
            NoteLock(state: .released, paths: ["docs/security.md"]),
            NoteLock(state: .waiting, paths: ["Makefile"]),
        ])
        #expect(digest.sections.map(\.state) == [.waiting, .acquired, .released])
        #expect(digest.sections.map(\.count) == [1, 1, 1])
        #expect(digest.sections[1].directories == [
            LockDigest.Directory(directory: "docs", files: ["setup.md"]),
        ])
    }

    /// An empty trail has nothing to say — the card renders no section at all rather than a
    /// zero-count summary line.
    @Test func emptyTrailIsEmpty() {
        let digest = LockDigest([])
        #expect(digest.isEmpty)
        #expect(digest.sections.isEmpty)
        #expect(digest.headline == "No file locks")
    }
}
