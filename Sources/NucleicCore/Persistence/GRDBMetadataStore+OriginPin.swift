import Foundation
import GRDB
import HydrangeaProtocol

/// H3 landing 1b (the origin pin): the `project_remote_pin` table (migration `v58-project-remote-pin`). Never a column
/// of `project`: a whole-row `saveProject` of a stale `Project` would then overwrite a pin. Every method is one
/// transaction.
private struct ProjectRemotePinRow: FetchableRecord {
    let projectID: String
    let name: String
    let role: String
    let fetchURL: String
    let pushURL: String?
    let lfsURL: String?
    let lfsPushURL: String?
    let source: String
    let sourceDeviceID: String?
    let confirmedAt: Double
    let confirmedOnDeviceID: String

    init(row: Row) {
        projectID = row["project_id"]
        name = row["name"]
        role = row["role"]
        fetchURL = row["fetch_url"]
        pushURL = row["push_url"]
        lfsURL = row["lfs_url"]
        lfsPushURL = row["lfs_push_url"]
        source = row["source"]
        sourceDeviceID = row["source_device_id"]
        confirmedAt = row["confirmed_at"]
        confirmedOnDeviceID = row["confirmed_on_device_id"]
    }

    /// nil for a row an older or newer build wrote with a value this build does not know.
    var pin: HostGitOriginPin? {
        guard let role = HostGitOriginPin.Role(rawValue: role), let source = HostGitOriginPin.Source(rawValue: source)
        else { return nil }
        return HostGitOriginPin(
            projectID: ProjectID(rawValue: projectID), name: name, role: role, fetchURL: fetchURL, pushURL: pushURL,
            lfsURL: lfsURL, lfsPushURL: lfsPushURL, source: source, sourceDeviceID: sourceDeviceID,
            confirmedAt: Date(timeIntervalSince1970: confirmedAt), confirmedOnDeviceID: confirmedOnDeviceID)
    }
}

extension GRDBMetadataStore {
    private static let remotePinColumns = """
        project_id, name, role, fetch_url, push_url, lfs_url, lfs_push_url, source, source_device_id, confirmed_at, \
        confirmed_on_device_id
        """

    /// S8: a pin read from the database is validated again by the rules a new one goes through (`validated`): the scheme
    /// lower-cased, every address free of any problem. One that fails counts as no pin (fail closed): it is left out and one
    /// log line says so, with the project's short hash and never an address. Validation runs in the caller's task (after the
    /// read), where a test's task-local seams are visible.
    private static func validatedPins(_ pins: [HostGitOriginPin]) -> [HostGitOriginPin] {
        pins.compactMap { pin in
            if let valid = HostGitOriginPinRules.validated(pin) { return valid }
            HostGitNotices.log(
                "hostgit.pin.invalid-stored project=\(HostGitNotices.repositoryHash(commonDirectory: pin.projectID.rawValue))",
                dedupeKey: nil)
            return nil
        }
    }

    public func remotePins(projectID: ProjectID) async throws -> [HostGitOriginPin] {
        let sql = "SELECT \(Self.remotePinColumns) FROM project_remote_pin WHERE project_id = ? ORDER BY name"
        let pins: [HostGitOriginPin] = try await writer.read { db in
            try ProjectRemotePinRow.fetchAll(db, sql: sql, arguments: [projectID.rawValue]).compactMap(\.pin)
        }
        return Self.validatedPins(pins)
    }

    public func allRemotePins() async throws -> [HostGitOriginPin] {
        let sql = "SELECT \(Self.remotePinColumns) FROM project_remote_pin ORDER BY project_id, name"
        let pins: [HostGitOriginPin] = try await writer.read { db in
            try ProjectRemotePinRow.fetchAll(db, sql: sql).compactMap(\.pin)
        }
        return Self.validatedPins(pins)
    }

    /// Upsert by (project, name); a `push-and-fetch` save first deletes the project's other `push-and-fetch` row (under
    /// another name), in the same write transaction, so the partial unique index never refuses a rename of the pin.
    public func saveRemotePin(_ pin: HostGitOriginPin) async throws {
        try await writer.write { db in
            if pin.role == .pushAndFetch {
                try db.execute(
                    sql: "DELETE FROM project_remote_pin WHERE project_id = ? AND role = ? AND name <> ?",
                    arguments: [pin.projectID.rawValue, HostGitOriginPin.Role.pushAndFetch.rawValue, pin.name])
            }
            try db.execute(
                sql: """
                    INSERT INTO project_remote_pin (
                        project_id, name, role, fetch_url, push_url, lfs_url, lfs_push_url, source, source_device_id,
                        confirmed_at, confirmed_on_device_id)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(project_id, name) DO UPDATE SET
                        role = excluded.role, fetch_url = excluded.fetch_url, push_url = excluded.push_url,
                        lfs_url = excluded.lfs_url, lfs_push_url = excluded.lfs_push_url, source = excluded.source,
                        source_device_id = excluded.source_device_id, confirmed_at = excluded.confirmed_at,
                        confirmed_on_device_id = excluded.confirmed_on_device_id
                    """,
                arguments: [
                    pin.projectID.rawValue, pin.name, pin.role.rawValue, pin.fetchURL, pin.pushURL, pin.lfsURL,
                    pin.lfsPushURL, pin.source.rawValue, pin.sourceDeviceID, pin.confirmedAt.timeIntervalSince1970,
                    pin.confirmedOnDeviceID,
                ])
        }
    }

    public func deleteRemotePins(projectID: ProjectID) async throws {
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM project_remote_pin WHERE project_id = ?", arguments: [projectID.rawValue])
        }
    }
}
