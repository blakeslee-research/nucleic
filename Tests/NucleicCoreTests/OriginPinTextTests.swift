import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

// H3 landing 1b, the origin pin (plan section 3.10): every text M100 to M109 is built once with hostile input: a project name
// holding quotation marks, a line break and 300 characters, a device name the same, and an address with a user name and a
// password. Each text holds no line break, no user name, no password, no `@` and no raw address, and is bounded. Leaks are
// tested with precomputed Booleans, so a failure prints a Boolean and never a value.

private let textMarker = "PIN-FIXTURE-NOT-A-SECRET"
private let textUser = "alice-the-user"

@Suite("Origin pin: the texts", .serialized)
struct OriginPinTextTests {
    private static let hostileName = "Pro\u{201C}ject\nname\u{201D}\u{2028}" + String(repeating: "x", count: 300)
    private static let hostileAddress = "https://\(textUser):\(textMarker)@github.com/owner/repo.git?token=1#frag"
    private static let scpAddress = "\(textUser)@github.com:owner/repo.git"

    private func allTexts() -> [(label: String, text: String)] {
        let name = Self.hostileName
        let address = Self.hostileAddress
        var texts: [(String, String)] = [
            ("M100 title", HostGitSettingsCaption.originPinSheetTitle(project: name)),
            ("M100 message", HostGitSettingsCaption.originPinSheetMessage),
            ("M100 names", HostGitSettingsCaption.originPinRepositoryNames(address: address, remoteName: "\u{201C}origin\u{201D}")),
            ("M100 names scp", HostGitSettingsCaption.originPinRepositoryNames(address: Self.scpAddress, remoteName: nil)),
            ("M100 names nothing", HostGitSettingsCaption.originPinRepositoryNames(address: nil, remoteName: nil)),
            ("M100b", HostGitSettingsCaption.originPinUsersRewrite(host: "github.com")),
            ("M100c", HostGitSettingsCaption.originPinLFSCheckbox(address: "https://lfs.example.invalid/o/r.git/info/lfs")),
            ("M111", HostGitSettingsCaption.originPinLFSOtherUploadServer),
            ("M112", HostGitSettingsCaption.originPinLFSNotStored),
            ("M115", HostGitSettingsCaption.originPinLFSCannotBeUsed(reason: HostGitSettingsCaption.originPinProblem(.localPath))),
            ("M116", HostGitSettingsCaption.originPinLFSKeepStored(address: "https://lfs.example.invalid/o/r.git/info/lfs")),
            ("M113", HostGitSettingsCaption.originPinPublishRefused),
            ("M102", HostGitSettingsCaption.originPinDiffers(
                remoteName: "\u{201C}origin\u{201D}", repositoryAddress: address, pinnedAddress: Self.scpAddress)),
            ("M103", HostGitSettingsCaption.originPinRepositoryRemoteRow),
            ("M103b", HostGitSettingsCaption.originPinRemotesReadOnly),
            ("M106 pin", HostGitSettingsCaption.originPinCardNote(hasPin: true, lfsServerStored: false)),
            ("M106 pin and LFS", HostGitSettingsCaption.originPinCardNote(hasPin: true, lfsServerStored: true)),
            ("M106 no pin", HostGitSettingsCaption.originPinCardNote(hasPin: false, lfsServerStored: false)),
            ("M107", HostGitSettingsCaption.originPinCloneUnconfirmed(project: name, device: name)),
            ("M109", HostGitSettingsCaption.originPinPublishNote(address: address)),
            ("M109 scp", HostGitSettingsCaption.originPinPublishNote(address: Self.scpAddress)),
        ]
        for action in [HostGitOriginPinRequired.Action.push, .fetch, .pullRequest, .restore, .tunnel] {
            texts.append(("M101 \(action.rawValue)", HostGitSettingsCaption.originPinRequired(project: name, action: action)))
        }
        let problems: [HostGitPinnedURLProblem] = [
            .empty, .startsWithDash, .controlCharacter, .localPath, .fileScheme, .gitProtocol, .remoteHelper,
            .unsupportedScheme, .carriesPassword, .carriesQueryOrFragment, .notPlainCharacters, .hostNotPlain,
        ]
        for problem in problems {
            texts.append(("M104 \(problem.rawValue)", HostGitSettingsCaption.originPinProblem(problem)))
        }
        texts.append(("M105", HostGitSettingsCaption.originPinProblem(
            .carriesPassword, withoutPassword: "https://\(textUser)@github.com/owner/repo.git")))
        texts.append(("M105 from the raw address", HostGitSettingsCaption.originPinProblem(
            .carriesPassword, withoutPassword: address)))
        return texts
    }

    /// No text holds a line break or paragraph separator, the user name, the password, an `@`, a query or a fragment, or a
    /// run of the 300 characters of a hostile name (the name is cut at 80). Fails with `shownForm` returning its argument
    /// or `pinProjectName` not cutting.
    @Test(.timeLimit(.minutes(2))) func everyTextIsPlainBoundedAndHoldsNoSecret() {
        for (label, text) in allTexts() {
            let hasBreak = text.unicodeScalars.contains { $0 == "\n" || $0 == "\r" || $0 == "\u{2028}" || $0 == "\u{2029}" }
            #expect(!hasBreak, "\(label) holds a line break")
            let leaked = text.contains(textMarker) || text.contains(textUser) || text.contains("@")
                || text.contains("token=1") || text.contains("#frag")
            #expect(!leaked, "\(label) holds a secret part of an address")
            let uncut = text.contains(String(repeating: "x", count: 100))
            #expect(!uncut, "\(label) holds the whole hostile name")
            #expect(text.count < 700, "\(label) is not bounded (\(text.count) characters)")
            #expect(!text.isEmpty, "\(label) is empty")
        }
    }

    /// The texts say what the plan says they say: the title quotes the project; M101 names the action and the button;
    /// M100's line shows the host in bold and no user name; M102 shows the repository's host and the pinned host; M105
    /// names the address without its password; M107 names the device; M109 gives the command with the shown address.
    /// Fails with any of those sentences changed in `HostGitNoticeTexts` (the plan's wording: M100 to M109).
    @Test(.timeLimit(.minutes(2))) func theTextsSayWhatThePlanSays() {
        let title = HostGitSettingsCaption.originPinSheetTitle(project: "Demo")
        #expect(title == "Where does \u{201C}Demo\u{201D} live?")
        #expect(HostGitSettingsCaption.originPinSheetTitle(project: "  \n ") == "Where does this project live?")
        for action in [HostGitOriginPinRequired.Action.push, .fetch, .pullRequest, .restore, .tunnel] {
            let text = HostGitSettingsCaption.originPinRequired(project: "Demo", action: action)
            #expect(text.hasPrefix("Nucleic didn't "))
            #expect(text.contains("\u{201C}Demo\u{201D}: you haven't confirmed where this project lives yet."))
            #expect(text.hasSuffix("Choose Confirm Address…, then try again."))
        }
        #expect(HostGitSettingsCaption.originPinRequired(project: "Demo", action: .push).contains("push this chat's work"))
        #expect(HostGitSettingsCaption.originPinRequired(project: "Demo", action: .pullRequest).contains("open the pull request"))
        let names = HostGitSettingsCaption.originPinRepositoryNames(
            address: "https://\(textUser)@github.com/o/r.git", remoteName: "\u{201C}origin\u{201D}")
        #expect(names == "The project's git settings name: https://**github.com**/o/r.git (remote \u{201C}origin\u{201D}).")
        #expect(HostGitSettingsCaption.originPinRepositoryNames(address: nil, remoteName: nil)
            == "The project's git settings name no address.")
        let differs = HostGitSettingsCaption.originPinDiffers(
            remoteName: "\u{201C}origin\u{201D}", repositoryAddress: "https://evil.example.invalid/o/r.git",
            pinnedAddress: "https://github.com/o/r.git")
        #expect(differs.contains("**evil.example.invalid**") && differs.contains("**github.com**"))
        #expect(differs.hasPrefix("The project's git settings name another address for \u{201C}origin\u{201D}: "))
        let password = HostGitSettingsCaption.originPinProblem(
            .carriesPassword, withoutPassword: "https://\(textUser)@github.com/o/r.git")
        #expect(password.contains("\u{201C}https://github.com/o/r.git\u{201D}"), "M105 shows the address as it shows every address")
        #expect(password.contains("Managed Git or your git credential helper"))
        #expect(HostGitSettingsCaption.originPinProblem(.localPath) == HostGitSettingsCaption.originPinProblem(.fileScheme))
        #expect(HostGitSettingsCaption.originPinCloneUnconfirmed(project: "Demo", device: "Studio")
            == "\u{201C}Demo\u{201D} can't be cloned onto this Mac: its address isn't confirmed on \u{201C}Studio\u{201D} yet. "
                + "Confirm it there in the project's Remotes settings, then try again.")
        #expect(HostGitSettingsCaption.originPinPublishNote(address: "https://github.com/o/r.git")
            == "Nucleic didn't add this address to the repository's own git settings. For your own git in Terminal, run: "
                + "git remote add origin https://github.com/o/r.git")
        // M100c shows the WHOLE address that will be stored, host in bold (S1).
        let checkbox = HostGitSettingsCaption.originPinLFSCheckbox(address: "https://lfs.example.invalid/o/r.git/info/lfs")
        #expect(checkbox == "Use the Git LFS server this project's .lfsconfig file names "
            + "(https://**lfs.example.invalid**/o/r.git/info/lfs) for its large files")
        // M110 (S5), M111, M112 and M113 say what the rulings say they say.
        #expect(HostGitSettingsCaption.originPinProblem(.notPlainCharacters).contains("xn--"))
        #expect(HostGitSettingsCaption.originPinProblem(.notPlainCharacters).contains("plain characters"))
        #expect(HostGitSettingsCaption.originPinLFSOtherUploadServer.contains("different Git LFS upload server"))
        // M111 is true whether the box is ticked or not (it says nothing about "the server above"); M112 offers Change… and
        // M115 does not (there is no checkbox to find there) and gives the reason; M114 and M116 (second fix round).
        #expect(HostGitSettingsCaption.originPinLFSOtherUploadServer
            == "The repository also names a different Git LFS upload server. Nucleic never uses it.")
        #expect(HostGitSettingsCaption.originPinLFSNotStored.contains("Choose Change…"))
        let cannot = HostGitSettingsCaption.originPinLFSCannotBeUsed(reason: "Because.")
        #expect(cannot == "This project's .lfsconfig file names a Git LFS server that Nucleic can't use, so large files go to "
            + "the Git LFS server of the address above. Because.")
        #expect(!cannot.contains("Change…"))
        #expect(HostGitSettingsCaption.originPinProblem(.hostNotPlain)
            == "Write the host plainly: letters, digits, dots and hyphens, with no \u{201C}%\u{201D} in it.")
        #expect(HostGitSettingsCaption.originPinLFSKeepStored(address: "https://lfs.example.invalid/o/r")
            == "Keep the Git LFS server stored for this project (https://**lfs.example.invalid**/o/r)")
        #expect(HostGitSettingsCaption.originPinPublishRefused.contains("Change…"))
        #expect(HostGitSettingsCaption.originPinPublishRefused.contains("Remotes card"))
        // M106 is true with and without an address and says which Git LFS server is used.
        let withoutPin = HostGitSettingsCaption.originPinCardNote(hasPin: false, lfsServerStored: false)
        #expect(withoutPin.contains("only at an address you confirm") && !withoutPin.contains("which you confirmed"))
        #expect(!withoutPin.contains("below") && !withoutPin.contains("Git LFS"))
        let withPin = HostGitSettingsCaption.originPinCardNote(hasPin: true, lfsServerStored: false)
        #expect(withPin.contains("only at the address below") && withPin.contains("Git LFS server of that address"))
        #expect(HostGitSettingsCaption.originPinCardNote(hasPin: true, lfsServerStored: true).contains("Git LFS server stored below"))
        // M101 for the tunnel's host.
        #expect(HostGitSettingsCaption.originPinRequired(project: "Demo", action: .tunnel).contains("set up the SSH tunnel"))
        #expect(HostGitSettingsCaption.originPinUsersRewrite(host: "mirror.example.invalid")
            == "Your own git settings send this address to **mirror.example.invalid**.")
    }
}
