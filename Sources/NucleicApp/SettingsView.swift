import SwiftUI

/// App settings — currently the Apple Intelligence model used for chat summaries
/// and auto-generated session names.
struct SettingsView: View {
    @AppStorage(IntelligenceChoice.storageKey) private var choiceRaw = IntelligenceChoice.onDevice.rawValue

    private var choice: IntelligenceChoice {
        IntelligenceChoice(rawValue: choiceRaw) ?? .onDevice
    }

    var body: some View {
        Form {
            Section("Apple Intelligence") {
                Picker("Model", selection: $choiceRaw) {
                    ForEach(IntelligenceChoice.allCases) { option in
                        Text(option.label).tag(option.rawValue)
                    }
                }
                .pickerStyle(.radioGroup)

                Text(choice.detail)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Status") {
                LabeledContent("On-device model", value: IntelligenceAvailability.status(for: .onDevice))
                LabeledContent("Private Cloud Compute", value: IntelligenceAvailability.status(for: .privateCloudCompute))
            }
            .font(.callout)

            Text("Used to summarize conversations and name new chats from your first message. Your code is only sent to Apple's models, never to third parties.")
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .padding()
    }
}
