import SwiftUI

/// Renders a `mcp__nucleic__host_exec` approval — the agent asking to run a shell command on
/// the macOS **host**, OUTSIDE the sandbox container — as a structured card instead of the raw
/// `{"command": …}` JSON blob the generic detail box would show.
///
/// Two things matter when granting this gate, so the card surfaces both: the header names the
/// tool being called (a monospaced badge of the fully-qualified tool name) and flags that it
/// escapes the sandbox, and the command itself is shown in a pretty, bounded monospaced block —
/// wrapping to fit and scrolling only once it's genuinely tall — so the user can read exactly
/// what will run on their machine before allowing it.
struct HostExecCard: View {
    @Environment(\.appPalette) private var palette
    /// The shell command the agent wants to run on the host.
    let command: String
    /// The fully-qualified tool being invoked (e.g. `mcp__nucleic__host_exec`), shown verbatim
    /// so it's unambiguous which tool the approval gates.
    var toolName: String
    /// The card's accent — `attention` in a pending approval.
    var tint: Color? = nil

    /// Host execution always carries the attention accent: it's never the calm default path.
    private var accent: Color { tint ?? palette.attention }

    /// Past this height the command block scrolls instead of growing, so a long command can't
    /// push the Allow/Deny buttons off-screen. Mirrors `ApprovalDetailBox`.
    private let maxHeight: CGFloat = 220
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            header
            commandBlock
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(accent.opacity(0.06))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(accent.opacity(0.16), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    /// Names what's being gated: a host-machine glyph, a plain-language line, and the
    /// fully-qualified tool name as a monospaced badge so the exact tool is never in doubt.
    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: "desktopcomputer")
                .font(.callout).foregroundStyle(accent).frame(width: 16)
            VStack(alignment: .leading, spacing: 4) {
                Text("Run on host machine")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(AppTheme.primaryText)
                HStack(spacing: 6) {
                    Text(toolName)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(accent)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(accent.opacity(0.12), in: Capsule())
                        .textSelection(.enabled)
                    Text("outside the sandbox")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
    }

    /// The command itself, pretty-printed in a bounded monospaced block. The text wraps and the
    /// box sizes to its content — a short command sits in a snug block — and only begins
    /// scrolling once the content exceeds `maxHeight`.
    private var commandBlock: some View {
        ScrollView(.vertical) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("$")
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(accent.opacity(0.7))
                Text(command)
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(AppTheme.primaryText)
                    .textSelection(.enabled)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(10)
            .background(GeometryReader { geo in
                Color.clear.preference(key: HostExecHeightKey.self, value: geo.size.height)
            })
        }
        // Until the first measurement lands, show the content at full height so it never
        // flashes as a zero-height sliver.
        .frame(height: contentHeight == 0 ? nil : min(contentHeight, maxHeight))
        .onPreferenceChange(HostExecHeightKey.self) { contentHeight = $0 }
        .background(accent.opacity(0.05), in: .rect(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(accent.opacity(0.12), lineWidth: 1))
    }
}

private struct HostExecHeightKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
