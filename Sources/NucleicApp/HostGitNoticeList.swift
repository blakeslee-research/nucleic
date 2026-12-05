import SwiftUI
import NucleicCore

/// A standing strip while there are git notices nobody has looked at yet ("N git notices", with a "Show" button), in the
/// style of `GitRecoveryStrip` (a translucent deep amber under the toolbar glass, white text). The notices are the ones
/// Nucleic's own git raised: the red bar that clears after a few seconds is not the only place to read them, and a
/// notice of a check Nucleic ran by itself in the background has no red bar at all. "Show" opens the list
/// (`HostGitNoticeListSheet`, presented by `RootView` through `HostGitNoticeHistory.listPresented`); "Done" in the list
/// marks them looked at, and the strip goes until a new notice arrives.
struct HostGitNoticeStrip: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        let history = store.hostGitNoticeHistory
        let unseen = history.unseenCount
        if unseen > 0 {
            let text = unseen == 1 ? "1 git notice" : "\(unseen) git notices"
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.bubble.fill")
                    .font(.system(size: 15, weight: .heavy))
                    .accessibilityHidden(true)
                Text(text)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 12)
                Button("Show") { history.listPresented = true }
                    .buttonStyle(.plain)
                    .font(.caption.weight(.heavy))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(.white.opacity(0.16), in: .capsule)
                    .help("Show the recent git notices")
                    .accessibilityLabel("Show recent git notices")
            }
            .foregroundStyle(.white.opacity(0.92))
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity)
            .background(Color(red: 0.70, green: 0.36, blue: 0.04).opacity(0.88))
            .help(text)
            // `.contain`, not `.combine`: the button inside stays its own element, with its own label.
            .accessibilityElement(children: .contain)
        }
    }
}

/// The list of the last 20 git notices, newest first: when, which project or chat, the text as it was shown, whether it
/// came from a check Nucleic ran by itself or from an action of the user, and how many times it was raised. "Clear"
/// empties the list; "Done" marks every notice looked at and closes the sheet.
struct HostGitNoticeListSheet: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        let history = store.hostGitNoticeHistory
        VStack(alignment: .leading, spacing: 14) {
            Text("Recent git notices").font(.title2).bold()
            Text("What Nucleic's own git told you lately, kept here after the red bar goes away. The last 20 are kept until you quit.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if history.entries.isEmpty {
                Text("No git notices.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(history.entries) { entry in
                            HostGitNoticeRow(entry: entry)
                        }
                    }
                }
                .frame(maxHeight: 420)
            }

            HStack {
                Button("Clear") { history.clear() }
                    .disabled(history.entries.isEmpty)
                Spacer()
                Button("Done") {
                    history.markSeen()
                    history.listPresented = false
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}

private struct HostGitNoticeRow: View {
    let entry: HostGitNoticeEntry

    private var subject: String {
        switch (entry.projectName, entry.chatTitle) {
        case let (project?, chat?): return "\(project) · \(chat)"
        case let (project?, nil): return project
        case let (nil, chat?): return chat
        case (nil, nil): return "A repository"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(entry.time, format: .dateTime.hour().minute().second())
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(subject).font(.callout.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 8)
                Text(entry.isBackground ? "background check" : "your action")
                    .font(.caption2.weight(.heavy))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: .capsule)
                if entry.count > 1 {
                    Text("×\(entry.count)")
                        .font(.caption.weight(.heavy).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .help("Raised \(entry.count) times")
                }
            }
            Text(entry.text)
                .font(.callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }
}
