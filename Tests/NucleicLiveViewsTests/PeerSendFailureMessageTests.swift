import Foundation
import HydrangeaProtocol
import NucleicLiveViews
import Testing

@Suite("Peer send failure message")
struct PeerSendFailureMessageTests {
    private func message(
        _ result: SyncClient.SendResult, _ subject: PeerSendFailureMessage.Subject,
        _ device: PeerSendFailureMessage.Device = .mac
    ) -> String? {
        PeerSendFailureMessage.message(for: result, subject: subject, host: "Studio", device: device)
    }

    @Test("a sent message needs no words")
    func sentIsNil() {
        #expect(message(.sent, .command) == nil)
        #expect(message(.sent, .approvalAnswer) == nil)
        #expect(message(.sent, .typedMessage) == nil)
        #expect(message(.sent, .command, .iPhone) == nil)
    }

    @Test("no session says the device is not connected to that host and that nothing was sent")
    func noSessionCommand() throws {
        #expect(message(.noSession, .command)
            == "This Mac isn’t connected to Studio right now, so nothing was sent.")
        #expect(message(.noSession, .command, .iPhone)
            == "This iPhone isn’t connected to Studio right now, so nothing was sent.")
    }

    @Test("an unsent approval answer says the approval is still waiting")
    func noSessionApproval() {
        let text = message(.noSession, .approvalAnswer, .iPhone)
        #expect(text == "This iPhone isn’t connected to Studio right now, so your answer wasn’t sent. "
            + "The approval is still waiting.")
    }

    @Test("a refused command says it could not be sent as it is, and names no cause")
    func refusedCommand() {
        #expect(message(.refused, .command)
            == "That couldn’t be sent to Studio as it is. Nothing was changed.")
    }

    @Test("a refused approval answer says it has to be answered on the Mac that runs the chat, by name")
    func refusedApproval() {
        #expect(message(.refused, .approvalAnswer)
            == "Your answer couldn’t be sent to Studio as it is. It has to be answered on Studio "
            + "itself; the approval is still waiting.")
    }

    @Test("a refusal does not claim a cause, since sealing can fail for more than one")
    func refusalNamesNoCause() {
        for subject in [PeerSendFailureMessage.Subject.command, .approvalAnswer, .typedMessage] {
            let text = (message(.refused, subject) ?? "").lowercased()
            #expect(!text.isEmpty)
            #expect(!text.contains("nested"))
            #expect(!text.contains("deep"))
        }
    }

    @Test("the three outcomes read differently, and only a sent one reads as nothing")
    func outcomesAreDistinct() {
        let results: [SyncClient.SendResult] = [.sent, .noSession, .refused]
        for subject in [PeerSendFailureMessage.Subject.command, .approvalAnswer, .typedMessage] {
            let texts = results.map { message($0, subject) }
            #expect(texts[0] == nil)
            #expect(texts[1] != nil)
            #expect(texts[2] != nil)
            #expect(texts[1] != texts[2])
        }
    }

    @Test("a host with no name reads as 'the other Mac' on a Mac and 'your Mac' on an iPhone")
    func blankHostName() {
        for blank in ["", "   ", "\n"] {
            #expect(PeerSendFailureMessage.message(
                for: .noSession, subject: .command, host: blank, device: .mac)
                == "This Mac isn’t connected to the other Mac right now, so nothing was sent.")
            #expect(PeerSendFailureMessage.message(
                for: .noSession, subject: .command, host: blank, device: .iPhone)
                == "This iPhone isn’t connected to your Mac right now, so nothing was sent.")
            #expect(PeerSendFailureMessage.message(
                for: .refused, subject: .approvalAnswer, host: blank, device: .mac)
                == "Your answer couldn’t be sent to the other Mac as it is. It has to be answered "
                + "on the other Mac itself; the approval is still waiting.")
        }
    }

    @Test("the words use no internal names")
    func plainWords() {
        let all: [SyncClient.SendResult] = [.noSession, .refused]
        let subjects: [PeerSendFailureMessage.Subject] = [.command, .approvalAnswer, .typedMessage]
        for result in all {
            for subject in subjects {
                for device in [PeerSendFailureMessage.Device.mac, .iPhone] {
                    let text = (message(result, subject, device) ?? "").lowercased()
                    #expect(!text.isEmpty)
                    for jargon in ["session", "noSession", "refused", "sendresult", "wire", "cbor"] {
                        #expect(!text.contains(jargon.lowercased()), "\(text) mentions \(jargon)")
                    }
                }
            }
        }
    }

    @Test("a typed message that has no connection says it was not sent, by host name")
    func noSessionTypedMessage() {
        #expect(message(.noSession, .typedMessage)
            == "This Mac isn’t connected to Studio right now, so your message wasn’t sent.")
        #expect(message(.noSession, .typedMessage, .iPhone)
            == "This iPhone isn’t connected to Studio right now, so your message wasn’t sent.")
    }

    @Test("a refused typed message says it could not be sent as it is, and names no cause")
    func refusedTypedMessage() {
        #expect(message(.refused, .typedMessage)
            == "Your message couldn’t be sent to Studio as it is.")
    }

    @Test("a typed message to a host with no name reads as 'the other Mac'")
    func typedMessageBlankHost() {
        for blank in ["", "  ", "\n"] {
            #expect(PeerSendFailureMessage.message(
                for: .noSession, subject: .typedMessage, host: blank, device: .mac)
                == "This Mac isn’t connected to the other Mac right now, so your message wasn’t sent.")
            #expect(PeerSendFailureMessage.message(
                for: .refused, subject: .typedMessage, host: blank, device: .mac)
                == "Your message couldn’t be sent to the other Mac as it is.")
        }
    }
}
