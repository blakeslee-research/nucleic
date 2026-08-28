import AppKit
import Foundation
import NucleicCore

/// The developer handoff emitted in a problem-report notification.
///
/// `nucleic://resolve-report` never accepts prompt text, routing choices, or an arbitrary file URL
/// from the sender. It carries only a signed `api.nucleic.blakeslee.xyz` report capability; the
/// app supplies its own small prompt and trusted Debugging/Deep routing seed after validating and
/// downloading the machine-readable report. This keeps the potentially large JSON out of the
/// prompt while still passing it through the ordinary new-chat send pipeline as a removable
/// attachment.
enum SessionReportDeepLink {
    static let basePrompt = "Investigate this Nucleic session problem report and resolve the underlying issue."
    static let maximumReportBytes = 75 * 1024 * 1024

    struct Target: Equatable, Sendable {
        let reportID: String
        let reportURL: URL
    }

    enum LinkError: LocalizedError, Equatable {
        case invalidLink
        case untrustedReportURL
        case downloadFailed
        case reportTooLarge
        case invalidReport

        var errorDescription: String? {
            switch self {
            case .invalidLink: "The Resolve in Nucleic link is invalid."
            case .untrustedReportURL: "The link does not point to a signed Nucleic report."
            case .downloadFailed: "The signed report could not be downloaded. It may have expired."
            case .reportTooLarge: "The report is larger than Nucleic can attach."
            case .invalidReport: "The downloaded file is not the expected Nucleic report."
            }
        }
    }

    static func target(from deepLink: URL) throws -> Target {
        guard deepLink.scheme?.lowercased() == "nucleic",
              deepLink.host?.lowercased() == "resolve-report",
              deepLink.path.isEmpty || deepLink.path == "/",
              let components = URLComponents(url: deepLink, resolvingAgainstBaseURL: false)
        else { throw LinkError.invalidLink }

        let idValues = components.queryItems?.filter { $0.name == "id" }.compactMap(\.value) ?? []
        let reportValues = components.queryItems?.filter { $0.name == "report" }.compactMap(\.value) ?? []
        guard idValues.count == 1, reportValues.count == 1,
              isValidReportID(idValues[0]),
              let reportURL = URL(string: reportValues[0])
        else { throw LinkError.invalidLink }

        guard reportURL.scheme?.lowercased() == "https",
              reportURL.host?.lowercased() == "api.nucleic.blakeslee.xyz",
              reportURL.port == nil,
              reportURL.user == nil,
              reportURL.password == nil,
              reportURL.fragment == nil,
              reportURL.path == "/v1/session-report/\(idValues[0])",
              let reportComponents = URLComponents(url: reportURL, resolvingAgainstBaseURL: false),
              reportComponents.queryItems?.first(where: { $0.name == "expires" })?.value != nil,
              reportComponents.queryItems?.first(where: { $0.name == "token" })?.value != nil
        else { throw LinkError.untrustedReportURL }

        return Target(reportID: idValues[0], reportURL: reportURL)
    }

    static func prepare(_ deepLink: URL) async throws -> NewChatComposerSeed {
        try await prepare(deepLink) { request in
            try await URLSession.shared.data(for: request)
        }
    }

    static func prepare(
        _ deepLink: URL,
        fetch: (URLRequest) async throws -> (Data, URLResponse)
    ) async throws -> NewChatComposerSeed {
        let target = try target(from: deepLink)
        var request = URLRequest(
            url: target.reportURL,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 90)
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await fetch(request)
        } catch {
            throw LinkError.downloadFailed
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw LinkError.downloadFailed
        }
        if http.expectedContentLength > Int64(maximumReportBytes)
            || data.count > maximumReportBytes
        {
            throw LinkError.reportTooLarge
        }
        guard http.value(forHTTPHeaderField: "Content-Type")?
            .lowercased().hasPrefix("application/json") == true,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["id"] as? String == target.reportID,
              object["kind"] as? String == "nucleic.session-problem-report",
              object["diagnostics"] is [String: Any]
        else { throw LinkError.invalidReport }

        return NewChatComposerSeed(
            prompt: basePrompt,
            attachments: [PendingAttachment(
                filename: "nucleic-session-report-\(target.reportID).json",
                data: data)],
            sendImmediately: true,
            purposeOverride: .debugging,
            intelligenceLevelOverride: .deep)
    }

    @MainActor
    static func open(_ deepLink: URL, in store: AppStore) async {
        do {
            let seed = try await prepare(deepLink)
            store.presentNewChatComposer(background: false, seed: seed)
            NSApp.activate(ignoringOtherApps: true)
        } catch let error as LinkError {
            store.lastError = error.localizedDescription
        } catch {
            store.lastError = LinkError.downloadFailed.localizedDescription
        }
    }

    private static func isValidReportID(_ value: String) -> Bool {
        value.range(
            of: #"^[A-Za-z0-9][A-Za-z0-9_-]{0,255}$"#,
            options: .regularExpression) != nil
    }
}
