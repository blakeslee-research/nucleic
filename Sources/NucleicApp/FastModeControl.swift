import NucleicCore
import SwiftUI

/// What the composer's fast-mode control shows for one chat. A pure value, so every state and its
/// wording can be tested without a view.
struct FastModePresentation: Equatable {
    enum State: Equatable {
        /// Standard speed; pressing turns fast mode on.
        case off
        /// The next turn runs fast.
        case on
        /// Fast mode is set, but the current model has no fast tier, so turns run at standard speed.
        case waiting
        /// Nothing to turn on: the current model has no fast tier.
        case unavailable
    }

    let state: State
    /// The user's model, and the one that serves it in fast mode when that differs.
    let model: String?
    let orchestra: Bool

    /// - Parameters:
    ///   - model: the chat's chosen model, or nil while it is still being routed.
    ///   - orchestra: the chat fans out. Its workers may run a model with a fast tier even when the
    ///     supervisor's has none, so the control stays live there.
    init(enabled: Bool, model: String?, orchestra: Bool) {
        self.model = model
        self.orchestra = orchestra
        let supported = model == nil || orchestra || FastMode.servingModel(for: model) != nil
        state = switch (enabled, supported) {
        case (true, true): .on
        case (true, false): .waiting
        case (false, true): .off
        case (false, false): .unavailable
        }
    }

    private var modelName: String { model.map(ModelCatalog.displayName) ?? "This model" }

    /// "Opus 5.6 has no fast mode, so fast turns run on Opus 5.5." Nil when the model serves itself.
    var substitutionNote: String? {
        guard let model, let serving = FastMode.servingModel(for: model), serving != model else {
            return nil
        }
        return "\(modelName) has no fast mode, so fast turns run on \(ModelCatalog.displayName(serving))."
    }

    var help: String {
        switch state {
        case .off:
            return "Fast mode off. Turn it on for responses up to 2.5× faster, at a higher price per token."
        case .on:
            let scope = orchestra
                ? "The supervisor and its workers run fast on models that support it, from their next turn."
                : "This chat runs fast from its next turn."
            return ["Fast mode on. \(scope)", substitutionNote, "Billed at fast mode rates."]
                .compactMap { $0 }.joined(separator: " ")
        case .waiting:
            return "Fast mode is on, but \(modelName) doesn't support it, so turns run at standard speed. "
                + "It resumes when you pick Fable or Opus."
        case .unavailable:
            return "\(modelName) doesn't support fast mode. Pick Fable or Opus to use it."
        }
    }

    var accessibilityValue: String {
        switch state {
        case .off: "Off"
        case .on: "On"
        case .waiting: "On, not supported by \(modelName)"
        case .unavailable: "Unavailable"
        }
    }
}

/// The composer's fast-mode toggle. It sits beside the Intelligence rail because speed is a property
/// of the model choice, not of the automation controls on the left.
///
/// Off it is a bare glyph, so it costs the row almost nothing; on it gains its name, because a state
/// that costs money should be readable at a glance rather than inferred from a tint. The glyph is a
/// hare rather than a bolt, which already means Auto in this same row.
///
/// The first time it is turned on, a popover says what it costs. After that it is one click.
struct FastModeControl: View {
    let presentation: FastModePresentation
    /// Set in a chat that already has history, where a change of speed re-reads it uncached.
    var hasHistory = false
    var isEnabled = true
    var accent: Color
    var onChange: (Bool) -> Void

    @AppStorage("nucleic.fastMode.costAcknowledged") private var costAcknowledged = false
    @State private var confirming = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isOn: Bool { presentation.state == .on || presentation.state == .waiting }

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 4) {
                Image(systemName: isOn ? "hare.fill" : "hare")
                    // The two symbols report different bounds; a fixed footprint keeps them aligned.
                    .frame(width: 20, height: 16)
                if isOn { Text("Fast").fixedSize() }
            }
            .font(.subheadline)
            .foregroundStyle(presentation.state == .on ? accent : Color.secondary)
            .opacity(presentation.state == .waiting ? 0.7 : 1)
            .padding(.horizontal, 4)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled || presentation.state == .unavailable)
        // macOS drops `.help` on a disabled control, and unavailable is when the reason matters most.
        .overlay {
            if presentation.state == .unavailable {
                Color.clear.contentShape(Rectangle()).help(presentation.help)
            }
        }
        .help(presentation.help)
        .accessibilityLabel("Fast mode")
        .accessibilityValue(presentation.accessibilityValue)
        .accessibilityAddTraits(.isToggle)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isOn)
        .popover(isPresented: $confirming, arrowEdge: .top) { costNotice }
    }

    private func toggle() {
        if isOn {
            onChange(false)
        } else if costAcknowledged {
            onChange(true)
        } else {
            confirming = true
        }
    }

    private var costNotice: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Turn on fast mode?", systemImage: "hare.fill")
                .font(.headline)
            Text(
                "Claude responds up to 2.5× faster at a higher price per token. On a Claude "
                    + "subscription, fast mode is paid for with usage credits, not your plan's included usage.")
            if let note = presentation.substitutionNote { Text(note) }
            if presentation.orchestra {
                Text("In Orchestra it applies to the supervisor and its workers, so costs add up faster.")
            }
            if hasHistory {
                Text(
                    "The next turn re-reads this conversation at the fast rate. Switching back and "
                        + "forth repeats that cost.")
            }
            HStack {
                Link("Pricing", destination: URL(string: "https://code.claude.com/docs/en/fast-mode")!)
                    .font(.callout)
                Spacer()
                Button("Cancel") { confirming = false }
                    .keyboardShortcut(.cancelAction)
                Button("Turn On") {
                    costAcknowledged = true
                    confirming = false
                    onChange(true)
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 2)
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 320)
        .padding(16)
    }
}
