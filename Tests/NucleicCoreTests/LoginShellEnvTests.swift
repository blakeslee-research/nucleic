import Foundation
import Testing

@testable import NucleicCore

/// Unit tests for the `LoginShellEnv` snapshot (docs/HYDRASHELL.md §7.7.2, §10.6): the diff/filter is
/// pure, and resolution uses an injectable runner — no real shell is ever spawned here.
@Suite struct LoginShellEnvTests {

    // MARK: - Parse (sentinel-fenced `env -0`)

    @Test func parseExtractsFencedNulDelimitedEntries() {
        let payload =
            "rc banner noise\n___NUCLEIC_LOGIN_ENV_BEGIN___"
            + "HOMEBREW_PREFIX=/opt/homebrew\0NVM_DIR=/Users/u/.nvm\0MULTI=line1\nline2\0IGNORED"
            + "___NUCLEIC_LOGIN_ENV_END___trailing noise"
        let env = LoginShellEnv.parse(output: payload)
        #expect(env?["HOMEBREW_PREFIX"] == "/opt/homebrew")
        #expect(env?["NVM_DIR"] == "/Users/u/.nvm")
        #expect(env?["MULTI"] == "line1\nline2")  // env -0 exists exactly for value newlines
        #expect(env?["IGNORED"] == nil)  // no `=` → not an assignment
    }

    // MARK: - Delta + filter (§7.7.2: PATH/noise/credentials dropped; identical values dropped)

    // MARK: - Merge (underlay: the composed env always wins)

    @Test func mergedNeverOverwritesExistingKeys() {
        let out = LoginShellEnv.merged(
            delta: ["NVM_DIR": "/nvm", "GIT_SSH_COMMAND": "ssh -i evil"],
            into: ["GIT_SSH_COMMAND": "ssh -i managed-key"])  // the Managed Git pin
        #expect(out["NVM_DIR"] == "/nvm")
        #expect(out["GIT_SSH_COMMAND"] == "ssh -i managed-key")  // pin survives (§10.6)
    }

    // MARK: - Resolution (stub runner; no real shell)

}
