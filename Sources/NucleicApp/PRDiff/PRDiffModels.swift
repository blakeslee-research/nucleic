import Foundation
import NucleicCore

enum PRDiffLayout: String, CaseIterable, Identifiable {
    case sideBySide
    case unified

    var id: Self { self }
    var label: String {
        switch self {
        case .sideBySide: "Split"
        case .unified: "Unified"
        }
    }

    var glyph: String {
        switch self {
        case .sideBySide: "rectangle.split.2x1"
        case .unified: "rectangle.split.1x2"
        }
    }
}

/// Stable review-thread coordinates. Identity deliberately includes the file, side, and provider
/// line number; a line moving in a refreshed patch should not silently retain an old comment UI.
struct PRDiffLineAnchor: Hashable, Sendable, Identifiable {
    enum Side: String, Hashable, Sendable {
        case old
        case new
    }

    let filename: String
    let side: Side
    let lineNumber: Int
    var id: Self { self }
}

/// Both coordinates represented by one rendered row. Unified context rows have two; additions and
/// deletions have one. Affordance builders receive this set and can choose the GitHub review side.
struct PRDiffLineAnchors: Hashable, Sendable {
    let old: PRDiffLineAnchor?
    let new: PRDiffLineAnchor?

    var primary: PRDiffLineAnchor? { new ?? old }

    var available: [PRDiffLineAnchor] {
        [old, new].compactMap { $0 }
    }

    static func make(
        filename: String,
        line: UnifiedPatch.Line?,
        gutterStyle: PRDiffGutterStyle
    ) -> PRDiffLineAnchors {
        let old = line?.oldLineNumber.map {
            PRDiffLineAnchor(filename: filename, side: .old, lineNumber: $0)
        }
        let new = line?.newLineNumber.map {
            PRDiffLineAnchor(filename: filename, side: .new, lineNumber: $0)
        }
        switch gutterStyle {
        case .unified: return PRDiffLineAnchors(old: old, new: new)
        case .old: return PRDiffLineAnchors(old: old, new: nil)
        case .new: return PRDiffLineAnchors(old: nil, new: new)
        }
    }
}

struct PRDiffFileModel: Identifiable, Sendable {
    let file: GitHubPullRequestFile
    let patch: UnifiedPatch?
    let hunks: [PRDiffHunkModel]
    let lineCount: Int

    var id: String { file.filename }

    nonisolated init(file: GitHubPullRequestFile) {
        self.file = file
        guard let source = file.patch, !source.isEmpty else {
            patch = nil
            hunks = []
            lineCount = 0
            return
        }

        let parsed = UnifiedPatch.parse(source)
        patch = parsed
        var offset = parsed.preamble.count
        var built: [PRDiffHunkModel] = []
        built.reserveCapacity(parsed.hunks.count)
        for hunk in parsed.hunks {
            built.append(PRDiffHunkModel(hunk: hunk, sourceOffset: offset))
            offset += hunk.lines.count
        }
        hunks = built
        lineCount = parsed.lineCount
    }
}

struct PRDiffHunkModel: Identifiable, Sendable {
    let hunk: UnifiedPatch.Hunk
    /// Number of patch lines before this hunk (including a full-diff preamble).
    let sourceOffset: Int
    let sideRows: [PRDiffSideRow]

    var id: Int { hunk.id }

    nonisolated init(hunk: UnifiedPatch.Hunk, sourceOffset: Int) {
        self.hunk = hunk
        self.sourceOffset = sourceOffset
        self.sideRows = Self.makeSideRows(hunk.lines, sourceOffset: sourceOffset)
    }

    private nonisolated static func makeSideRows(
        _ lines: [UnifiedPatch.Line], sourceOffset: Int
    ) -> [PRDiffSideRow] {
        var rows: [PRDiffSideRow] = []
        rows.reserveCapacity(lines.count)
        var index = 0

        while index < lines.count {
            let line = lines[index]
            switch line.kind {
            case .context:
                rows.append(PRDiffSideRow(
                    id: line.id, sourceOffset: sourceOffset + index,
                    left: line, right: line, spanning: nil))
                index += 1

            case .raw:
                rows.append(PRDiffSideRow(
                    id: line.id, sourceOffset: sourceOffset + index,
                    left: nil, right: nil, spanning: line))
                index += 1

            case .addition:
                rows.append(PRDiffSideRow(
                    id: line.id, sourceOffset: sourceOffset + index,
                    left: nil, right: line, spanning: nil))
                index += 1

            case .deletion:
                let deletionStart = index
                while index < lines.count, lines[index].kind == .deletion { index += 1 }
                let deletionEnd = index
                let additionStart = index
                while index < lines.count, lines[index].kind == .addition { index += 1 }
                let additionEnd = index
                let count = max(deletionEnd - deletionStart, additionEnd - additionStart)

                for offset in 0..<count {
                    let leftIndex = deletionStart + offset
                    let rightIndex = additionStart + offset
                    let left = leftIndex < deletionEnd ? lines[leftIndex] : nil
                    let right = rightIndex < additionEnd ? lines[rightIndex] : nil
                    let identifier = left?.id ?? right?.id ?? (sourceOffset + deletionStart + offset)
                    rows.append(PRDiffSideRow(
                        id: identifier,
                        sourceOffset: sourceOffset + deletionStart + offset,
                        left: left, right: right, spanning: nil))
                }
            }
        }
        return rows
    }
}

struct PRDiffSideRow: Identifiable, Sendable {
    let id: Int
    let sourceOffset: Int
    let left: UnifiedPatch.Line?
    let right: UnifiedPatch.Line?
    let spanning: UnifiedPatch.Line?
}

struct PRDiffInputKey: Hashable {
    struct File: Hashable {
        let filename: String
        let status: String
        let sha: String?
        let additions: Int
        let deletions: Int
        let patch: String?
    }

    let files: [File]

    init(_ inputs: [GitHubPullRequestFile]) {
        files = inputs.map {
            File(
                filename: $0.filename, status: $0.status, sha: $0.sha,
                additions: $0.additions, deletions: $0.deletions, patch: $0.patch)
        }
    }
}
