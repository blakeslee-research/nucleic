// macOS only: this file extends `MacVMEngine`, which Package.swift excludes on Linux and Windows
// (this file is not on that list), so it must compile to nothing there.
#if os(macOS)
import Foundation
import os

// MARK: - Base seal: silence system notifications and dismiss everything delivered
//
// Anything left in usernoted's store when the base powers off is re-presented on every clone's first
// login — a persistent alert posted during provisioning (Background Task Management's "… Extensions
// Added", from the System Settings gear) sat in the corner of every session's screen. So the last thing
// the readiness boot does before its clean power-off is run `scripts/macvm-quiet-notifications.sh`,
// which switches Apple's own notification sources off (browsers and third-party apps untouched) and
// empties the delivered/pending store.
//
// It rides the in-guest agent's exec channel rather than the provisioning Terminal because the store is
// usernoted's group container: only a Full-Disk-Access process can read or write it, and the agent is
// the one that has FDA. Best-effort: a base that is otherwise ready is never refused over a banner, but
// the outcome is logged either way.
extension MacVMEngine {
    /// The base seal's notification-quieting diagnostics, under the host's subsystem.
    nonisolated var quietLog: Logger {
        Logger(subsystem: configuration.guestBranding.logSubsystem, category: "macvm.notifications")
    }

    /// The bundled `scripts/macvm-quiet-notifications.sh` (packaged under `Resources/macvm/`), or, for a
    /// dev/SwiftPM run, the copy in the source tree. Mirrors ``resolvePolicyGrantsScript()``.
    func resolveQuietNotificationsScript() -> URL? {
        if let bundled = Bundle.main.resourceURL?
            .appendingPathComponent("macvm/macvm-quiet-notifications.sh"),
            FileManager.default.fileExists(atPath: bundled.path)
        {
            return bundled
        }
        return Self.devRepoRoot()?.appendingPathComponent("scripts/macvm-quiet-notifications.sh")
    }

    // MARK: - Pure helpers (unit-tested)

    /// The vsock `remoteBody` that runs `macvm-quiet-notifications.sh`: base64'd over stdin into a plain
    /// `bash`, like ``policyGrantsRemoteBody(scriptBase64:csreqHex:requireCsreq:user:verifyOnly:)`` but
    /// WITHOUT `sudo` — the stores are the login user's, and the agent's FDA is what opens them.
    static func quietNotificationsRemoteBody(scriptBase64: String) -> String {
        "printf %s \(shQuote(scriptBase64)) | /usr/bin/base64 --decode | /bin/bash"
    }

    /// What `macvm-quiet-notifications.sh` reported, parsed from its stdout markers.
    struct QuietNotificationsReport: Sendable, Equatable {
        /// Apple notification sources switched off this run (`NOTIF_SETTINGS disabled=`).
        var disabled: Int?
        /// Why the settings pass was skipped, when it was (`skipped=`; `nil` for `none`).
        var settingsSkipped: String?
        /// Delivered notifications before / after the store was emptied (`NOTIF_DELIVERED`).
        var deliveredBefore: String?
        var deliveredAfter: String?
        /// The script's own verdict (`QUIET_NOTIFICATIONS_OK`).
        var ok = false
        /// The reason after `QUIET_NOTIFICATIONS_FAIL:` when not OK.
        var failReason: String?

        var summary: String {
            "disabled=\(disabled.map(String.init) ?? "?") skipped=\(settingsSkipped ?? "none") "
                + "delivered=\(deliveredBefore ?? "?")→\(deliveredAfter ?? "?") ok=\(ok)"
        }
    }

    static func parseQuietNotificationsMarkers(_ output: String) -> QuietNotificationsReport {
        var report = QuietNotificationsReport()
        func fields(_ line: Substring) -> [String: String] {
            var result: [String: String] = [:]
            for token in line.split(separator: " ") {
                let kv = token.split(separator: "=", maxSplits: 1).map(String.init)
                if kv.count == 2 { result[kv[0]] = kv[1] }
            }
            return result
        }
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("NOTIF_SETTINGS ") {
                let kv = fields(line.dropFirst("NOTIF_SETTINGS ".count))
                report.disabled = kv["disabled"].flatMap(Int.init)
                report.settingsSkipped = kv["skipped"].flatMap { $0 == "none" ? nil : $0 }
            } else if line.hasPrefix("NOTIF_DELIVERED ") {
                let kv = fields(line.dropFirst("NOTIF_DELIVERED ".count))
                report.deliveredBefore = kv["before"]
                report.deliveredAfter = kv["after"]
            } else if line == "QUIET_NOTIFICATIONS_OK" {
                report.ok = true
            } else if line.hasPrefix("QUIET_NOTIFICATIONS_FAIL") {
                report.ok = false
                if let colon = line.firstIndex(of: ":") {
                    report.failReason = String(line[line.index(after: colon)...])
                        .trimmingCharacters(in: .whitespaces)
                }
            }
        }
        return report
    }
}

#if arch(arm64)
extension MacVMEngine {
    /// Run `macvm-quiet-notifications.sh` on a booted base whose agent has already answered. Never
    /// throws: every failure is logged and the seal proceeds. Call it LAST before the power-off, so
    /// nothing the readiness checks themselves provoke can land in the store after it has been emptied.
    func quietBaseNotifications(instance: MacVMInstance, label: String) async {
        guard let scriptURL = resolveQuietNotificationsScript(),
              let script = try? Data(contentsOf: scriptURL)
        else {
            hostLog("notifications: bundled scripts/macvm-quiet-notifications.sh not found — skipped")
            quietLog.error("quiet-notifications script missing; base sealed with its notification store as-is")
            return
        }
        let body = Self.quietNotificationsRemoteBody(scriptBase64: script.base64EncodedString())
        do {
            let channel = try await openExecChannel(
                instance: instance, label: label, workdir: nil, env: [:], remoteBody: body)
            async let outText = Self.drainLines(channel.stdoutLines)
            async let errText = Self.drainLines(channel.stderrLines)
            let outcome = await Self.awaitExit(channel, timeoutNanos: 60 * 1_000_000_000)
            let stdout = await outText
            let stderr = await errText
            guard case .exited = outcome else {
                hostLog("notifications: quiet script did not return within 60s — skipped"
                    + (stderr.isEmpty ? "" : " (stderr: \(stderr.suffix(300)))"))
                quietLog.error("quiet-notifications script timed out")
                return
            }
            let report = Self.parseQuietNotificationsMarkers(stdout)
            if report.ok {
                hostLog("notifications: system sources silenced, delivered cleared (\(report.summary))")
            } else {
                hostLog("notifications: NOT fully cleared — \(report.failReason ?? "no verdict") "
                    + "(\(report.summary))")
                quietLog.error(
                    "quiet-notifications incomplete: \(report.summary, privacy: .public)")
            }
        } catch {
            hostLog("notifications: could not run the quiet script — \(error)")
            quietLog.error("quiet-notifications exec failed: \(String(describing: error), privacy: .public)")
        }
    }
}
#endif
#endif  // os(macOS)
