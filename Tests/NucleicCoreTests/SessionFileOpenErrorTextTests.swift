import Foundation
import Testing

@_spi(HostSafety) @testable import NucleicCore
@_spi(HostSafety) import HydrangeaHostSafety

/// A PIN of the text a user and a log line see for a failed file open, as it is now.
///
/// `SessionFileOpen.Failure` used to be a struct of NucleicCore; since host-git round U1 (OPT-2.6) it is the shared
/// module's `DescriptorFileOpen.Failure`. A Swift error that is neither `LocalizedError` nor `CustomNSError` takes its
/// NSError domain from its module-qualified type name, so the DOMAIN and the default `localizedDescription` changed
/// with the move (difference U1-D10, accepted by the owner on 2026-12-11):
///
///     before: The operation couldn't be completed. (NucleicCore.SessionFileOpen.Failure error 1.)
///     now:    The operation couldn't be completed. (HydrangeaHostSafety.DescriptorFileOpen.Failure error 1.)
///
/// (macOS says "couldn’t", with the typographic apostrophe; Linux says "could not".) The code is 1 for every errno, and
/// `userInfo` is empty. What did NOT change is `description`, the text `String(describing:)` and `String(reflecting:)`
/// give: `errno N (strerror)`. A conformance added in the app cannot restore the old domain on macOS (the NSError
/// bridging takes the domain from the type's own module there), so these literals pin the new state; a later change
/// to any of them should be deliberate. Where a user can see such a text, the type should carry a real message of its
/// own, in its own module, before or when it moves.
@Suite struct SessionFileOpenErrorTextTests {
  /// (errno, strerror text). Only errnos whose number and text agree on both platforms are listed with one text;
  /// `0` and `9999` carry each platform's text.
  static let cases: [(code: Int32, text: String)] = {
    var rows: [(code: Int32, text: String)] = [
      (1, "Operation not permitted"),
      (2, "No such file or directory"),
      (13, "Permission denied"),
      (17, "File exists"),
      (20, "Not a directory"),
      (21, "Is a directory"),
      (22, "Invalid argument"),
      (27, "File too large"),
    ]
    #if canImport(Darwin)
    rows.append((0, "Undefined error: 0"))
    rows.append((9999, "Unknown error: 9999"))
    #else
    rows.append((0, "Success"))
    rows.append((9999, "Unknown error 9999"))
    #endif
    return rows
  }()

  /// `localizedDescription`, whatever the errno: the module-named domain, code 1.
  static let localizedText: String = {
    #if canImport(Darwin)
    return "The operation couldn\u{2019}t be completed. (HydrangeaHostSafety.DescriptorFileOpen.Failure error 1.)"
    #else
    return "The operation could not be completed. (HydrangeaHostSafety.DescriptorFileOpen.Failure error 1.)"
    #endif
  }()

  @Test func localizedDescriptionIsTheModuleNamedDefaultText() {
    for row in Self.cases {
      let error: any Error = SessionFileOpen.Failure(code: row.code)
      #expect(error.localizedDescription == Self.localizedText, "errno \(row.code)")
    }
  }

  @Test func descriptionAndReflectionAreUnchangedByTheMove() {
    for row in Self.cases {
      let error: any Error = SessionFileOpen.Failure(code: row.code)
      let expected = "errno \(row.code) (\(row.text))"
      #expect(String(describing: error) == expected, "errno \(row.code)")
      #expect(String(reflecting: error) == expected, "errno \(row.code)")
    }
  }

  @Test func theNSErrorDomainCodeAndUserInfoArePinned() {
    for row in Self.cases {
      let error: any Error = SessionFileOpen.Failure(code: row.code)
      let bridged = error as NSError
      #expect(bridged.domain == "HydrangeaHostSafety.DescriptorFileOpen.Failure", "errno \(row.code)")
      #expect(bridged.code == 1, "errno \(row.code)")
      #expect(bridged.userInfo.isEmpty, "errno \(row.code)")
    }
  }

  @Test func theThrownTypeStillComesBackThroughACatchOfTheAppsName() throws {
    // The move changed the bridged NSError, not the Swift value: a `catch` of the app's name still binds.
    do {
      _ = try SessionFileOpen.openExisting("/nonexistent-\(UUID().uuidString)/x", .read)
      Issue.record("expected a failure")
    } catch let failure as SessionFileOpen.Failure {
      #expect(failure.isMissing)
      #expect(failure.localizedDescription == Self.localizedText)
    }
  }
}
