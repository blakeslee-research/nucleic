import Foundation

/// A tolerant, presentation-ready model of a unified diff.
///
/// GitHub's pull-request file endpoint supplies only the `@@` hunks, while local git diffs
/// commonly include file headers first. ``parse(_:)`` accepts both shapes. Text it cannot
/// classify is preserved either in ``preamble`` or as a ``Line/Kind/raw`` line; malformed input
/// therefore loses structure, never content, and never traps.
public struct UnifiedPatch: Sendable, Equatable {
    public struct LineRange: Sendable, Equatable {
        public let start: Int
        public let count: Int

        public init(start: Int, count: Int) {
            self.start = start
            self.count = count
        }
    }

    public struct Hunk: Sendable, Equatable, Identifiable {
        public let id: Int
        public let header: String
        public let oldRange: LineRange
        public let newRange: LineRange
        /// The optional text following the second `@@`, without its one separating space.
        public let context: String
        public let lines: [Line]

        public init(
            id: Int,
            header: String,
            oldRange: LineRange,
            newRange: LineRange,
            context: String,
            lines: [Line]
        ) {
            self.id = id
            self.header = header
            self.oldRange = oldRange
            self.newRange = newRange
            self.context = context
            self.lines = lines
        }
    }

    public struct Line: Sendable, Equatable, Identifiable {
        public enum Kind: Sendable, Equatable {
            case context
            case addition
            case deletion
            /// An unrecognized line retained verbatim. Its line numbers are always `nil`.
            case raw
        }

        /// Stable within one parsed patch, including across view updates using that parse.
        public let id: Int
        public let kind: Kind
        /// Content without the unified-diff `+`, `-`, or space prefix. Raw text is verbatim.
        public let text: String
        public let oldLineNumber: Int?
        public let newLineNumber: Int?
        /// Character-offset ranges (not UTF-8/UTF-16 offsets) emphasized by a word diff.
        public var intralineHighlights: [Range<Int>]
        /// True when a following `\\ No newline at end of file` marker described this line.
        public var hasNoNewlineMarker: Bool
        /// Paired old/new lines that differ only in whitespace can be visually de-emphasized.
        public var isWhitespaceOnlyChange: Bool

        public init(
            id: Int,
            kind: Kind,
            text: String,
            oldLineNumber: Int?,
            newLineNumber: Int?,
            intralineHighlights: [Range<Int>] = [],
            hasNoNewlineMarker: Bool = false,
            isWhitespaceOnlyChange: Bool = false
        ) {
            self.id = id
            self.kind = kind
            self.text = text
            self.oldLineNumber = oldLineNumber
            self.newLineNumber = newLineNumber
            self.intralineHighlights = intralineHighlights
            self.hasNoNewlineMarker = hasNoNewlineMarker
            self.isWhitespaceOnlyChange = isWhitespaceOnlyChange
        }
    }

    public struct IntralineDiff: Sendable, Equatable {
        public let oldRanges: [Range<Int>]
        public let newRanges: [Range<Int>]

        public init(oldRanges: [Range<Int>], newRanges: [Range<Int>]) {
            self.oldRanges = oldRanges
            self.newRanges = newRanges
        }
    }

    /// Full-diff headers and other raw lines before the first valid hunk.
    public let preamble: [String]
    public let hunks: [Hunk]

    public init(preamble: [String] = [], hunks: [Hunk] = []) {
        self.preamble = preamble
        self.hunks = hunks
    }

    public var isEmpty: Bool { preamble.isEmpty && hunks.isEmpty }
    public var lineCount: Int { preamble.count + hunks.reduce(0) { $0 + $1.lines.count } }

    /// Parses a GitHub or git unified patch. `nil` and the empty string both produce an empty
    /// model so callers can retain the distinction (for example, a binary file) at the data edge.
    public static func parse(_ patch: String?) -> UnifiedPatch {
        guard let patch, !patch.isEmpty else { return UnifiedPatch() }

        var sourceLines = patch.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                var value = String(line)
                if value.last == "\r" { value.removeLast() }
                return value
            }
        // A terminal newline is a separator, not an extra malformed line. A genuinely blank
        // patch was handled above; blank lines inside a patch remain present.
        if sourceLines.last == "" { sourceLines.removeLast() }

        var preamble: [String] = []
        var hunks: [Hunk] = []
        var currentHeader: ParsedHeader?
        var currentLines: [Line] = []
        var oldLine = 0
        var newLine = 0
        var nextLineID = 0

        func finishHunk() {
            guard let currentHeader else { return }
            applyIntralineDiffs(to: &currentLines)
            hunks.append(Hunk(
                id: hunks.count,
                header: currentHeader.raw,
                oldRange: currentHeader.oldRange,
                newRange: currentHeader.newRange,
                context: currentHeader.context,
                lines: currentLines))
            currentLines.removeAll(keepingCapacity: true)
        }

        for sourceLine in sourceLines {
            if let parsed = parseHeader(sourceLine) {
                finishHunk()
                currentHeader = parsed
                oldLine = parsed.oldRange.start
                newLine = parsed.newRange.start
                continue
            }

            guard currentHeader != nil else {
                preamble.append(sourceLine)
                continue
            }

            if sourceLine == "\\ No newline at end of file" {
                if !currentLines.isEmpty {
                    currentLines[currentLines.count - 1].hasNoNewlineMarker = true
                } else {
                    currentLines.append(Line(
                        id: nextLineID, kind: .raw, text: sourceLine,
                        oldLineNumber: nil, newLineNumber: nil))
                    nextLineID += 1
                }
                continue
            }

            let line: Line
            if sourceLine.first == " " {
                line = Line(
                    id: nextLineID, kind: .context, text: String(sourceLine.dropFirst()),
                    oldLineNumber: oldLine, newLineNumber: newLine)
                oldLine += 1
                newLine += 1
            } else if sourceLine.first == "+" {
                line = Line(
                    id: nextLineID, kind: .addition, text: String(sourceLine.dropFirst()),
                    oldLineNumber: nil, newLineNumber: newLine)
                newLine += 1
            } else if sourceLine.first == "-" {
                line = Line(
                    id: nextLineID, kind: .deletion, text: String(sourceLine.dropFirst()),
                    oldLineNumber: oldLine, newLineNumber: nil)
                oldLine += 1
            } else {
                line = Line(
                    id: nextLineID, kind: .raw, text: sourceLine,
                    oldLineNumber: nil, newLineNumber: nil)
            }
            currentLines.append(line)
            nextLineID += 1
        }
        finishHunk()

        return UnifiedPatch(preamble: preamble, hunks: hunks)
    }

    /// Word-level changed ranges for one paired deletion/addition. Tokens retained by an LCS are
    /// left unhighlighted; very large lines use a bounded common-prefix/suffix fallback.
    public static func intralineDiff(old: String, new: String) -> IntralineDiff {
        guard old != new else { return IntralineDiff(oldRanges: [], newRanges: []) }

        let oldTokens = tokens(in: old)
        let newTokens = tokens(in: new)
        guard !oldTokens.isEmpty, !newTokens.isEmpty,
              oldTokens.count <= maximumLCSCells / newTokens.count
        else {
            return prefixSuffixDiff(old: old, new: new)
        }

        let columns = newTokens.count + 1
        var lengths = [UInt16](repeating: 0, count: (oldTokens.count + 1) * columns)
        for oldIndex in oldTokens.indices.reversed() {
            for newIndex in newTokens.indices.reversed() {
                let cell = oldIndex * columns + newIndex
                if token(oldTokens[oldIndex], in: old, equals: newTokens[newIndex], in: new) {
                    lengths[cell] = lengths[(oldIndex + 1) * columns + newIndex + 1] + 1
                } else {
                    lengths[cell] = max(
                        lengths[(oldIndex + 1) * columns + newIndex],
                        lengths[oldIndex * columns + newIndex + 1])
                }
            }
        }

        // When the two lines share no whole token, character prefix/suffix produces a much more
        // useful emphasis than painting both complete lines (notably for renamed identifiers).
        guard lengths[0] > 0 else { return prefixSuffixDiff(old: old, new: new) }

        var oldMatched = [Bool](repeating: false, count: oldTokens.count)
        var newMatched = [Bool](repeating: false, count: newTokens.count)
        var oldIndex = 0
        var newIndex = 0
        while oldIndex < oldTokens.count, newIndex < newTokens.count {
            if token(oldTokens[oldIndex], in: old, equals: newTokens[newIndex], in: new) {
                oldMatched[oldIndex] = true
                newMatched[newIndex] = true
                oldIndex += 1
                newIndex += 1
            } else if lengths[(oldIndex + 1) * columns + newIndex]
                        >= lengths[oldIndex * columns + newIndex + 1] {
                oldIndex += 1
            } else {
                newIndex += 1
            }
        }

        return IntralineDiff(
            oldRanges: changedRanges(tokens: oldTokens, matched: oldMatched),
            newRanges: changedRanges(tokens: newTokens, matched: newMatched))
    }
}

// MARK: - Parsing

private extension UnifiedPatch {
    struct ParsedHeader {
        let raw: String
        let oldRange: LineRange
        let newRange: LineRange
        let context: String
    }

    static func parseHeader(_ line: String) -> ParsedHeader? {
        guard line.hasPrefix("@@ "),
              let closing = line.range(of: " @@", range: line.index(line.startIndex, offsetBy: 3)..<line.endIndex)
        else { return nil }

        let rangeText = line[line.index(line.startIndex, offsetBy: 3)..<closing.lowerBound]
        let pieces = rangeText.split(separator: " ", omittingEmptySubsequences: true)
        guard pieces.count == 2,
              let oldRange = parseLineRange(pieces[0], prefix: "-"),
              let newRange = parseLineRange(pieces[1], prefix: "+")
        else { return nil }

        var context = String(line[closing.upperBound...])
        if context.first == " " { context.removeFirst() }
        return ParsedHeader(
            raw: line, oldRange: oldRange, newRange: newRange, context: context)
    }

    static func parseLineRange(_ text: Substring, prefix: Character) -> LineRange? {
        guard text.first == prefix else { return nil }
        let body = text.dropFirst()
        let pieces = body.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = pieces.first, let start = Int(first), start >= 0 else { return nil }
        let count: Int
        if pieces.count == 1 {
            count = 1
        } else {
            guard let parsedCount = Int(pieces[1]), parsedCount >= 0 else { return nil }
            count = parsedCount
        }
        return LineRange(start: start, count: count)
    }

    static func applyIntralineDiffs(to lines: inout [Line]) {
        var index = 0
        while index < lines.count {
            guard lines[index].kind == .deletion else {
                index += 1
                continue
            }

            let deletionStart = index
            while index < lines.count, lines[index].kind == .deletion { index += 1 }
            let deletionEnd = index
            let additionStart = index
            while index < lines.count, lines[index].kind == .addition { index += 1 }
            let additionEnd = index

            let deletionCount = deletionEnd - deletionStart
            let additionCount = additionEnd - additionStart
            guard deletionCount > 0, deletionCount == additionCount else { continue }

            for offset in 0..<deletionCount {
                let oldIndex = deletionStart + offset
                let newIndex = additionStart + offset
                let diff = intralineDiff(old: lines[oldIndex].text, new: lines[newIndex].text)
                lines[oldIndex].intralineHighlights = diff.oldRanges
                lines[newIndex].intralineHighlights = diff.newRanges

                let whitespaceOnly = lines[oldIndex].text != lines[newIndex].text
                    && lines[oldIndex].text.lazy.filter { !$0.isWhitespace }
                        .elementsEqual(lines[newIndex].text.lazy.filter { !$0.isWhitespace })
                lines[oldIndex].isWhitespaceOnlyChange = whitespaceOnly
                lines[newIndex].isWhitespaceOnlyChange = whitespaceOnly
            }
        }
    }
}

// MARK: - Intra-line diff

private extension UnifiedPatch {
    static let maximumLCSCells = 16_384

    enum TokenKind: Equatable {
        case word
        case whitespace
        case punctuation
    }

    struct Token {
        let stringRange: Range<String.Index>
        let characterRange: Range<Int>
        let kind: TokenKind
    }

    static func tokens(in text: String) -> [Token] {
        var result: [Token] = []
        result.reserveCapacity(min(text.count, 32))
        var index = text.startIndex
        var characterOffset = 0

        while index < text.endIndex {
            let start = index
            let startOffset = characterOffset
            let kind = tokenKind(text[index])
            index = text.index(after: index)
            characterOffset += 1

            if kind != .punctuation {
                while index < text.endIndex, tokenKind(text[index]) == kind {
                    index = text.index(after: index)
                    characterOffset += 1
                }
            }
            result.append(Token(
                stringRange: start..<index,
                characterRange: startOffset..<characterOffset,
                kind: kind))
        }
        return result
    }

    static func tokenKind(_ character: Character) -> TokenKind {
        if character.isWhitespace { return .whitespace }
        if character.isLetter || character.isNumber || character == "_" { return .word }
        return .punctuation
    }

    static func token(
        _ lhs: Token, in lhsText: String, equals rhs: Token, in rhsText: String
    ) -> Bool {
        lhs.kind == rhs.kind
            && lhsText[lhs.stringRange].elementsEqual(rhsText[rhs.stringRange])
    }

    static func changedRanges(tokens: [Token], matched: [Bool]) -> [Range<Int>] {
        var result: [Range<Int>] = []
        for (index, token) in tokens.enumerated() where !matched[index] {
            if let last = result.last, token.characterRange.lowerBound <= last.upperBound {
                result[result.count - 1] = last.lowerBound..<max(last.upperBound, token.characterRange.upperBound)
            } else {
                result.append(token.characterRange)
            }
        }
        return result
    }

    static func prefixSuffixDiff(old: String, new: String) -> IntralineDiff {
        var oldPrefix = old.startIndex
        var newPrefix = new.startIndex
        var prefixCount = 0
        while oldPrefix < old.endIndex, newPrefix < new.endIndex, old[oldPrefix] == new[newPrefix] {
            oldPrefix = old.index(after: oldPrefix)
            newPrefix = new.index(after: newPrefix)
            prefixCount += 1
        }

        var oldSuffix = old.endIndex
        var newSuffix = new.endIndex
        var suffixCount = 0
        while oldSuffix > oldPrefix, newSuffix > newPrefix {
            let oldPrevious = old.index(before: oldSuffix)
            let newPrevious = new.index(before: newSuffix)
            guard old[oldPrevious] == new[newPrevious] else { break }
            oldSuffix = oldPrevious
            newSuffix = newPrevious
            suffixCount += 1
        }

        let oldEnd = old.count - suffixCount
        let newEnd = new.count - suffixCount
        let oldRange = prefixCount < oldEnd ? [prefixCount..<oldEnd] : []
        let newRange = prefixCount < newEnd ? [prefixCount..<newEnd] : []
        return IntralineDiff(oldRanges: oldRange, newRanges: newRange)
    }
}
