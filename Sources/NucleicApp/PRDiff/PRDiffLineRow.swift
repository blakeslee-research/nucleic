import SwiftUI
import AppKit
import NucleicCore

enum PRDiffGutterStyle {
    case unified
    case old
    case new
}

/// The reusable per-line seam for Wave-2 review threads.
///
/// Both affordance builders receive stable ``PRDiffLineAnchors`` and sit outside the selectable
/// code text. The empty-affordance initializer is what v1 uses; a comment button/popover can be
/// added later without changing hunk layout, gutters, or the anchor identity contract.
struct PRDiffLineRow<LeadingAffordance: View, TrailingAffordance: View>: View {
    @Environment(\.appPalette) private var palette
    @AppStorage(ColorVisionMode.storageKey) private var colorVisionRaw = ColorVisionMode.standard.rawValue
    @State private var isHovering = false

    let filename: String
    let line: UnifiedPatch.Line?
    let gutterStyle: PRDiffGutterStyle
    let language: LanguageSyntax
    let leadingAffordance: (PRDiffLineAnchors) -> LeadingAffordance
    let trailingAffordance: (PRDiffLineAnchors) -> TrailingAffordance

    init(
        filename: String,
        line: UnifiedPatch.Line?,
        gutterStyle: PRDiffGutterStyle,
        language: LanguageSyntax,
        @ViewBuilder leadingAffordance: @escaping (PRDiffLineAnchors) -> LeadingAffordance,
        @ViewBuilder trailingAffordance: @escaping (PRDiffLineAnchors) -> TrailingAffordance
    ) {
        self.filename = filename
        self.line = line
        self.gutterStyle = gutterStyle
        self.language = language
        self.leadingAffordance = leadingAffordance
        self.trailingAffordance = trailingAffordance
    }

    var body: some View {
        let anchors = anchors
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            gutters
            leadingAffordance(anchors)
                .opacity(isHovering ? 1 : 0)
                .allowsHitTesting(isHovering)
            Text(marker)
                .font(codeFont)
                .foregroundStyle(markerTint)
                .frame(width: 18, alignment: .center)
            Text(styledText)
                .font(codeFont)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.trailing, 10)
            if line?.hasNoNewlineMarker == true {
                Image(systemName: "return")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .help("No newline at end of file")
                    .padding(.trailing, 6)
            }
            trailingAffordance(anchors)
            Spacer(minLength: 0)
        }
        .frame(minHeight: 20, alignment: .leading)
        .background(rowBackground)
        .opacity(line?.isWhitespaceOnlyChange == true ? 0.58 : 1)
        .textSelection(.enabled)
        .onHover { isHovering = $0 }
    }

    private var codeFont: Font { .system(size: 11, design: .monospaced) }

    @ViewBuilder private var gutters: some View {
        switch gutterStyle {
        case .unified:
            gutter(line?.oldLineNumber)
            gutter(line?.newLineNumber)
        case .old:
            gutter(line?.oldLineNumber)
        case .new:
            gutter(line?.newLineNumber)
        }
    }

    private func gutter(_ number: Int?) -> some View {
        Text(number.map(String.init) ?? "")
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
            .frame(width: 42, alignment: .trailing)
            .padding(.trailing, 7)
            .background(Color.secondary.opacity(0.045))
            .overlay(alignment: .trailing) { Rectangle().fill(AppTheme.hairline).frame(width: 1) }
    }

    private var marker: String {
        switch line?.kind {
        case .addition: "+"
        case .deletion: "−"
        case .context, .raw, nil: " "
        }
    }

    private var markerTint: Color {
        switch line?.kind {
        case .addition: palette.success
        case .deletion: palette.danger
        case .context, .raw, nil: .secondary
        }
    }

    private var rowBackground: Color {
        switch line?.kind {
        case .addition: palette.success.opacity(0.075)
        case .deletion: palette.danger.opacity(0.075)
        case .context, .raw, nil: Color.clear
        }
    }

    private var anchors: PRDiffLineAnchors {
        PRDiffLineAnchors.make(filename: filename, line: line, gutterStyle: gutterStyle)
    }

    private var styledText: AttributedString {
        let source = line?.text ?? ""
        let displayed = source.isEmpty ? " " : source
        var result = AttributedString(displayed)
        let mode = ColorVisionMode(rawValue: colorVisionRaw) ?? .standard
        let syntaxPalette = SyntaxTheme.palette(for: mode)
        result.foregroundColor = Color(nsColor: syntaxPalette.plain)

        if !source.isEmpty {
            for (range, token) in SyntaxScanner.tokens(in: source, language: language) {
                let lower = source.distance(from: source.startIndex, to: range.lowerBound)
                let upper = source.distance(from: source.startIndex, to: range.upperBound)
                if let attributedRange = attributedRange(lower..<upper, in: result) {
                    result[attributedRange].foregroundColor = Color(nsColor: syntaxPalette.color(token))
                }
            }

            for range in line?.intralineHighlights ?? [] {
                if let attributedRange = attributedRange(range, in: result) {
                    result[attributedRange].backgroundColor = markerTint.opacity(0.26)
                }
            }
        }
        return result
    }

    private func attributedRange(
        _ offsets: Range<Int>, in text: AttributedString
    ) -> Range<AttributedString.Index>? {
        let count = text.characters.count
        guard offsets.lowerBound >= 0,
              offsets.lowerBound < offsets.upperBound,
              offsets.upperBound <= count
        else { return nil }
        let lower = text.characters.index(text.startIndex, offsetBy: offsets.lowerBound)
        let upper = text.characters.index(lower, offsetBy: offsets.count)
        return lower..<upper
    }
}

extension PRDiffLineRow where LeadingAffordance == EmptyView, TrailingAffordance == EmptyView {
    init(
        filename: String,
        line: UnifiedPatch.Line?,
        gutterStyle: PRDiffGutterStyle,
        language: LanguageSyntax
    ) {
        self.init(
            filename: filename, line: line, gutterStyle: gutterStyle, language: language,
            leadingAffordance: { _ in EmptyView() },
            trailingAffordance: { _ in EmptyView() })
    }
}
