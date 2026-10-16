import SwiftUI
import NucleicCore

/// A takeover's question, in the chat it is about (platform plan B7): this Mac took the chat over
/// when its Mac stopped in the middle of a step, and the trace would not let it re-run that step
/// unasked. The card sits under the transcript note that announced the question and offers the
/// same two answers as Settings ▸ Remote ▸ Interrupted steps, through the same
/// `AppStore.answerResuscitationRedo`; answering removes the prompt, and with it this card and the
/// Settings row.
///
/// Modeled on ``MacVMOperatorRequestCard``: an attention-tinted card whose header says what is
/// being asked and whose body says why. The wording comes from `ResuscitationRedoPrompt`.
struct RedoAskCard: View {
    @Environment(\.appPalette) private var palette
    @Environment(AppStore.self) private var store
    let prompt: ResuscitationRedoPrompt
    /// An answer is on its way; both buttons wait for it.
    @State private var answering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Image(systemName: "questionmark.circle")
                    .font(.callout).foregroundStyle(palette.attention).frame(width: 16)
                VStack(alignment: .leading, spacing: 4) {
                    Text(prompt.cardTitle)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(AppTheme.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(prompt.cardBody(previousOwner: store.meshHostLabel(prompt.previousOwnerDeviceID)))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                Button("Re-run") { answer(rerun: true) }
                    .buttonStyle(.borderedProminent)
                    .help("Run step \(prompt.step) again from where the other Mac last saved")
                Button("Resume without re-running") { answer(rerun: false) }
                    .buttonStyle(.bordered)
                    .help("Leave step \(prompt.step) undone and carry on from your next message")
                if answering {
                    ProgressView().controlSize(.small)
                }
                Spacer(minLength: 0)
            }
            .controlSize(.small)
            .disabled(answering)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.attention.opacity(0.06))
        .overlay(
            RoundedRectangle(cornerRadius: 8).strokeBorder(palette.attention.opacity(0.16), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func answer(rerun: Bool) {
        answering = true
        let sessionID = prompt.sessionID
        Task {
            await store.answerResuscitationRedo(sessionID, rerun: rerun)
            answering = false
        }
    }
}
