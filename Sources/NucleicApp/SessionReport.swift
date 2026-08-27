import SwiftUI
import AppKit

/// The already-rendered, immutable session export handed from the transcript toolbar to the
/// report sheet. Preparing it before presentation pins the report to the chat the user clicked,
/// even if another window changes the store's open-session selection.
struct SessionReportAttachment: Identifiable {
    let id = UUID()
    let transcript: String
}

/// Explicit problem-report upload to the Nucleic edge Worker. This path deliberately does not
/// reuse the anonymous heartbeat install ID: a report is content the user chose to send, not a
/// usage identity, and keeping the two unlinkable preserves the heartbeat's privacy boundary.
enum SessionReportClient {
    static let endpoint = URL(string: "https://api.nucleic.blakeslee.xyz/v1/session-report")!
    static let maxTranscriptBytes = 25 * 1024 * 1024
    static let maxExplanationBytes = 8 * 1024

    struct ClientInfo: Codable, Equatable {
        let platform: String
        let osVersion: String
        let channel: String
        let appVersion: String
        let build: String
        let arch: String

        static var current: Self {
            let os = ProcessInfo.processInfo.operatingSystemVersion
            let build = BuildInfo.current
            return Self(
                platform: "macos",
                osVersion: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
                channel: build.channel.reportWireName,
                appVersion: build.version ?? "unknown",
                build: build.buildNumber ?? build.buildLabel,
                arch: architecture)
        }

        private static var architecture: String {
            #if arch(arm64)
            "arm64"
            #elseif arch(x86_64)
            "x86_64"
            #else
            "unknown"
            #endif
        }
    }

    struct Submission: Codable, Equatable {
        let schemaVersion: Int
        let transcript: String
        let explanation: String?
        let client: ClientInfo
    }

    private struct SubmissionResponse: Decodable {
        let id: String
    }

    enum Error: Swift.Error, LocalizedError, Equatable {
        case transcriptTooLarge
        case explanationTooLarge
        case rejected(status: Int, message: String)
        case invalidResponse

        var errorDescription: String? {
            switch self {
            case .transcriptTooLarge:
                "This chat is larger than the 25 MB report limit. Use the adjacent Export button to save it instead."
            case .explanationTooLarge:
                "The explanation is too long. Shorten it and try again."
            case .rejected(let status, let message):
                message.isEmpty ? "The report service returned HTTP \(status)." : message
            case .invalidResponse:
                "The report service returned an invalid response."
            }
        }
    }

    /// Build the exact request independently of transport so its privacy-sensitive wire shape is
    /// unit-testable (notably: no install ID, device ID, project fields, or request auth token).
    static func request(
        transcript: String,
        explanation: String,
        client: ClientInfo = .current,
        endpoint: URL = endpoint
    ) throws -> URLRequest {
        guard transcript.utf8.count <= maxTranscriptBytes else { throw Error.transcriptTooLarge }
        let note = explanation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard note.utf8.count <= maxExplanationBytes else { throw Error.explanationTooLarge }
        let submission = Submission(
            schemaVersion: 1,
            transcript: transcript,
            explanation: note.isEmpty ? nil : note,
            client: client)
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(submission)
        return request
    }

    static func submit(
        transcript: String,
        explanation: String,
        session: URLSession = .shared
    ) async throws -> String {
        let request = try request(transcript: transcript, explanation: explanation)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw Error.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            let message = String(decoding: data.prefix(512), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw Error.rejected(status: http.statusCode, message: message)
        }
        guard let result = try? JSONDecoder().decode(SubmissionResponse.self, from: data),
              !result.id.isEmpty
        else { throw Error.invalidResponse }
        return result.id
    }

    /// Preserve complete extended grapheme clusters while enforcing the server's UTF-8 byte cap.
    /// Used when a large paste lands in the optional explanation editor.
    static func limitedExplanation(_ value: String) -> String {
        guard value.utf8.count > maxExplanationBytes else { return value }
        var result = ""
        result.reserveCapacity(min(value.count, maxExplanationBytes))
        var bytes = 0
        for character in value {
            let next = String(character)
            let nextBytes = next.utf8.count
            guard bytes + nextBytes <= maxExplanationBytes else { break }
            result.append(character)
            bytes += nextBytes
        }
        return result
    }
}

private extension BuildChannel {
    var reportWireName: String {
        switch self {
        case .local: "dev"
        case .canary: "canary"
        case .beta: "beta"
        case .releaseCandidate: "rc"
        case .release: "stable"
        }
    }
}

/// Consent surface for sending a session transcript after an error or unexpected failure.
struct SessionReportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appPalette) private var palette

    let transcript: String

    @State private var explanation = ""
    @State private var sending = false
    @State private var reportID: String?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let reportID {
                success(reportID)
            } else {
                form
            }
        }
        .padding(20)
        .frame(width: 500)
        .interactiveDismissDisabled(sending)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.bubble")
                    .font(.title2)
                    .foregroundStyle(palette.danger)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Report a Problem").font(.title2).bold()
                    Text("Send this chat to Nucleic for investigation.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text("What were you doing?").font(.caption).foregroundStyle(.secondary)
                    Text("Optional").font(.caption2).foregroundStyle(.tertiary)
                    Spacer()
                }
                ZStack(alignment: .topLeading) {
                    if explanation.isEmpty {
                        Text("What failed, and what did you expect to happen?")
                            .font(.callout)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .allowsHitTesting(false)
                    }
                    TextEditor(text: $explanation)
                        .font(.callout)
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .onChange(of: explanation) { _, value in
                            let limited = SessionReportClient.limitedExplanation(value)
                            if limited != value { explanation = limited }
                        }
                }
                .frame(height: 120)
                .background(AppTheme.surface, in: .rect(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(AppTheme.hairline, lineWidth: 1))
            }

            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "lock.shield")
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                Text("This sends the full chat export, including prompts, agent replies, tool "
                    + "input and output, file paths, session metadata, and raw events. It may "
                    + "contain code or secrets. The report is stored privately in Cloudflare R2 "
                    + "for up to 90 days and used only to investigate the problem.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let failure {
                Text(failure)
                    .font(.caption)
                    .foregroundStyle(palette.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            HStack(spacing: 10) {
                Link("Privacy Policy", destination: URL(string: "https://nucleic.blakeslee.xyz/privacy")!)
                    .font(.caption)
                if sending { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.disabled(sending)
                Button("Send Report") { Task { await submit() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(sending)
            }
        }
    }

    private func success(_ id: String) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title2)
                    .foregroundStyle(palette.success)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Report Sent").font(.title2).bold()
                    Text("Thanks — the transcript is ready for investigation.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Report ID").font(.caption).foregroundStyle(.secondary)
                HStack {
                    Text(id).font(.callout.monospaced()).textSelection(.enabled)
                    Spacer()
                    Button("Copy", systemImage: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(id, forType: .string)
                    }
                }
            }
            Text("Keep this ID if you need to ask for the report to be deleted before its "
                + "90-day expiry.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func submit() async {
        sending = true
        failure = nil
        defer { sending = false }
        do {
            reportID = try await SessionReportClient.submit(
                transcript: transcript, explanation: explanation)
        } catch {
            failure = error.localizedDescription
        }
    }
}
