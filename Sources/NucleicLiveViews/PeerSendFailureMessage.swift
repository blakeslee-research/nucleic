import Foundation
import HydrangeaProtocol

/// What a user is told when a message to another Mac was not sent (tenancy decision aa). The Mac
/// and the iPhone app share this one mapping from the SDK's send result to plain words, so the two
/// apps never describe the same failure differently.
///
/// A message that was `.sent` needs no words, so it maps to `nil`; every caller keeps its success
/// behaviour for `nil` and shows the string otherwise. The text names the host the user chose and
/// says what the user can do next; it carries no internal names.
public enum PeerSendFailureMessage {
    /// The device that tried to send.
    public enum Device: Sendable, Equatable {
        case mac
        case iPhone

        var noun: String {
            switch self {
            case .mac: "This Mac"
            case .iPhone: "This iPhone"
            }
        }

        /// What to call a host that has no name.
        var unnamedHost: String {
            switch self {
            case .mac: "the other Mac"
            case .iPhone: "your Mac"
            }
        }
    }

    /// What was being sent: it decides the wording, because an approval answer has a next step
    /// (answer it on the host) and a command does not.
    public enum Subject: Sendable, Equatable {
        /// A command: a rename, a stop, a chat start.
        case command
        /// The user's answer to an approval card.
        case approvalAnswer
        /// A message the user typed into a chat on another Mac. The composer keeps the text, so
        /// the words say the message was not sent and nothing more.
        case typedMessage
    }

    /// The words for `result`, or nil when the message was sent.
    /// - Parameters:
    ///   - host: the name of the Mac the message was for. A blank name reads as "the other Mac"
    ///     (on a Mac) or "your Mac" (on an iPhone), never as a gap in the sentence.
    public static func message(
        for result: SyncClient.SendResult, subject: Subject, host rawHost: String, device: Device
    ) -> String? {
        let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = trimmed.isEmpty ? device.unnamedHost : trimmed
        switch result {
        case .sent:
            return nil
        case .noSession:
            switch subject {
            case .command:
                return "\(device.noun) isn’t connected to \(host) right now, so nothing was sent."
            case .approvalAnswer:
                return "\(device.noun) isn’t connected to \(host) right now, so your answer "
                    + "wasn’t sent. The approval is still waiting."
            case .typedMessage:
                return "\(device.noun) isn’t connected to \(host) right now, so your message "
                    + "wasn’t sent."
            }
        case .refused:
            switch subject {
            // No cause is named: sealing can fail for more than one reason, and a retry of the
            // same message cannot succeed whichever it was.
            case .command:
                return "That couldn’t be sent to \(host) as it is. Nothing was changed."
            case .approvalAnswer:
                return "Your answer couldn’t be sent to \(host) as it is. It has to be answered "
                    + "on \(host) itself; the approval is still waiting."
            case .typedMessage:
                return "Your message couldn’t be sent to \(host) as it is."
            }
        }
    }
}
