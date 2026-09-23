import SwiftUI
import NucleicCore

/// Pure editor state kept separate from SwiftUI so argument handling and config construction are testable.
enum MCPServerEditorLogic {
    static func parseArguments(_ text: String) throws -> [String] {
        var result: [String] = [], token = "", quote: Character?
        var tokenStarted = false
        var escaped = false
        for character in text {
            if escaped { token.append(character); tokenStarted = true; escaped = false; continue }
            if character == "\\" { tokenStarted = true; escaped = true; continue }
            if let activeQuote = quote {
                if character == activeQuote { quote = nil } else { token.append(character) }
            } else if character == "\"" || character == "'" {
                tokenStarted = true; quote = character
            } else if character.isWhitespace {
                if tokenStarted { result.append(token); token = ""; tokenStarted = false }
            } else { token.append(character); tokenStarted = true }
        }
        if escaped { token.append("\\") }
        guard quote == nil else { throw MCPServerEditorError.unterminatedQuote }
        if tokenStarted { result.append(token) }
        return result
    }

    static func formatArguments(_ arguments: [String]) -> String {
        arguments.map { argument in
            guard !argument.isEmpty else { return "\"\"" }
            guard argument.contains(where: { $0.isWhitespace || $0 == "\"" || $0 == "'" || $0 == "\\" }) else { return argument }
            return "\"" + argument.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }.joined(separator: " ")
    }

    /// Builds the config for `draft`, writes any newly typed secret, and hands the finished config to
    /// `commit`.
    ///
    /// The keychain is the one piece of this that outlives a failed save, so the ordering is part of
    /// the contract. `validate()` runs *before* the first secret is written: a draft with a bad name
    /// or an unparseable URL was never going to be saved, and it must not leave a keychain item
    /// behind. And every reference written here is removed again if anything later — another row, or
    /// `commit` itself — throws, so a save that fails halfway leaves nothing orphaned. Removal
    /// failures are swallowed deliberately; the original error is the one worth reporting.
    ///
    /// Main-actor isolated because `commit` closes over the store the sheet reads, which is
    /// main-actor state; nothing here needs to leave that actor.
    @MainActor
    static func save(
        draft: MCPServerDraft,
        secrets: some MCPEditorSecretWriting,
        commit: (MCPServerConfig) async throws -> Void
    ) async throws {
        var config = try draft.makeConfig()
        // Validated with the placeholder refs `makeConfig` synthesised. Nothing below changes the
        // shape validation looks at — only which reference each secret row points to.
        try config.validate()
        var written: [MCPSecretRef] = []
        do {
            for row in draft.values where row.isSecret && row.secretRef == nil && !row.text.isEmpty {
                guard let key = MCPServerDraft.normalizedKey(row) else { continue }
                let ref = MCPSecretRef(id: UUID().uuidString)
                try secrets.set(row.text, for: ref)
                written.append(ref)
                if case .stdio(let command, let args, var env) = config.transport {
                    env[key] = .secret(ref)
                    config.transport = .stdio(command: command, args: args, env: env)
                }
                if case .http(let url, var headers) = config.transport {
                    headers[key] = .secret(ref)
                    config.transport = .http(url: url, headers: headers)
                }
            }
            try await commit(config)
        } catch {
            for ref in written { try? secrets.remove(ref) }
            throw error
        }
    }
}

/// The slice of the secret store the editor's save path needs, so that path can be exercised against
/// an in-memory double instead of the real keychain.
protocol MCPEditorSecretWriting {
    func set(_ value: String, for ref: MCPSecretRef) throws
    func remove(_ ref: MCPSecretRef) throws
}

extension MCPSecretStore: MCPEditorSecretWriting {}

enum MCPServerEditorError: LocalizedError, Equatable {
    case unterminatedQuote
    /// Two rows claim the same environment variable or header name. Reported instead of collapsing
    /// them — the old dictionary build trapped on this, so a typo crashed the settings window.
    case duplicateKey(String)
    /// A row marked Secret with neither a stored reference nor a value typed in: saving it would
    /// persist a reference to a secret that was never written.
    case emptySecret(String)

    var errorDescription: String? {
        switch self {
        case .unterminatedQuote: "Arguments contain an unterminated quote."
        case .duplicateKey(let key): "duplicate variable \(key)"
        case .emptySecret(let key): "Secret \(key) has no value."
        }
    }
}

struct MCPServerDraft: Equatable {
    enum Transport: String, CaseIterable { case stdio, http }
    struct Value: Identifiable, Equatable {
        var id = UUID()
        var key = ""
        var text = ""
        var secretRef: MCPSecretRef?
        var isSecret = false
    }

    var id: String
    var name: String
    var transport: Transport
    var command: String
    var arguments: String
    var cwd: String
    var url: String
    var values: [Value]
    var placement: MCPServerPlacement
    var approvalMode: MCPServerApprovalMode
    var enabled: Bool

    init(config: MCPServerConfig? = nil) {
        id = config?.id ?? UUID().uuidString
        name = config?.name ?? ""
        placement = config?.placement ?? .host
        approvalMode = config?.approvalMode ?? .gated
        enabled = config?.enabled ?? true
        cwd = config?.cwd ?? ""
        command = ""; arguments = ""; url = ""; values = []
        switch config?.transport {
        case .stdio(let command, let args, let env):
            transport = .stdio; self.command = command; arguments = MCPServerEditorLogic.formatArguments(args)
            values = Self.values(from: env)
        case .http(let url, let headers):
            transport = .http; self.url = url.absoluteString; values = Self.values(from: headers)
        case nil: transport = .stdio
        }
    }

    private static func values(from source: [String: MCPEnvValue]) -> [Value] {
        source.sorted { $0.key < $1.key }.map { key, value in
            switch value {
            case .literal(let text): Value(key: key, text: text)
            case .secret(let ref): Value(key: key, text: "", secretRef: ref, isSecret: true)
            }
        }
    }

    /// Normalized key for a row, or nil for a blank row (which is simply dropped).
    static func normalizedKey(_ row: Value) -> String? {
        let key = row.key.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    func makeConfig() throws -> MCPServerConfig {
        var mapped: [String: MCPEnvValue] = [:]
        for row in values {
            guard let key = Self.normalizedKey(row) else { continue }
            guard mapped[key] == nil else { throw MCPServerEditorError.duplicateKey(key) }
            if row.isSecret {
                guard row.secretRef != nil || !row.text.isEmpty else {
                    throw MCPServerEditorError.emptySecret(key)
                }
                // A brand-new secret gets its real reference in `save()`, once the value has
                // actually been written to the store; this placeholder keeps the shape valid.
                mapped[key] = .secret(row.secretRef ?? MCPSecretRef(id: UUID().uuidString))
            } else {
                mapped[key] = .literal(row.text)
            }
        }
        let serverTransport: MCPServerTransport
        switch transport {
        case .stdio: serverTransport = .stdio(command: command, args: try MCPServerEditorLogic.parseArguments(arguments), env: mapped)
        case .http:
            guard let parsedURL = URL(string: url), !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw MCPServerNameError.emptyURL }
            serverTransport = .http(url: parsedURL, headers: mapped)
        }
        return MCPServerConfig(id: id, name: name.trimmingCharacters(in: .whitespacesAndNewlines), source: .nucleic,
            transport: serverTransport, placement: placement, approvalMode: approvalMode, enabled: enabled,
            cwd: cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : cwd)
    }
}

struct MCPServerEditorSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let existing: MCPServerConfig?
    @State private var draft: MCPServerDraft
    @State private var error: String?
    @State private var saving = false

    init(existing: MCPServerConfig? = nil) { self.existing = existing; _draft = State(initialValue: MCPServerDraft(config: existing)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(existing == nil ? "Add MCP Server" : "Edit MCP Server").font(.title2).bold()
            Form {
                Section("Identity") {
                    TextField("Name", text: $draft.name)
                    if !draft.name.isEmpty && !MCPServerConfig.validName(draft.name) { Text("Use letters, digits, underscores, or hyphens; begin with a letter or digit.").foregroundStyle(.red).font(.caption) }
                    Picker("Transport", selection: $draft.transport) { Text("stdio").tag(MCPServerDraft.Transport.stdio); Text("HTTP").tag(MCPServerDraft.Transport.http) }.pickerStyle(.segmented)
                }
                if draft.transport == .stdio {
                    Section("stdio") {
                        TextField("Command", text: $draft.command)
                        TextField("Arguments", text: $draft.arguments, prompt: Text("one per line or shell-style"))
                        TextField("Working directory (optional)", text: $draft.cwd)
                    }
                } else {
                    Section("HTTP") { TextField("URL", text: $draft.url) }
                }
                Section(draft.transport == .stdio ? "Environment" : "Headers") { valueRows }
                Section("Runtime") {
                    Picker("Placement", selection: $draft.placement) { Text("Host").tag(MCPServerPlacement.host); Text("Container").tag(MCPServerPlacement.container) }
                    Picker("Approval", selection: $draft.approvalMode) { Text("Gated").tag(MCPServerApprovalMode.gated); Text("Auto-allow").tag(MCPServerApprovalMode.autoAllow) }
                    Toggle("Enabled", isOn: $draft.enabled)
                }
            }.formStyle(.grouped)
            if let error { Text(error).foregroundStyle(.red).font(.caption) }
            HStack { Spacer(); Button("Cancel") { dismiss() }; Button("Save") { Task { await save() } }.buttonStyle(.borderedProminent).disabled(saving) }
        }.padding(20).frame(width: 520)
    }

    @ViewBuilder private var valueRows: some View {
        // `{ row in }`, not `{ $row in }`: see MCPServerValueRow.
        ForEach($draft.values) { row in
            MCPServerValueRow(row: row, transport: draft.transport, remove: remove)
        }
        Button { draft.values.append(.init()) } label: {
            Label(draft.transport == .stdio ? "Add Variable" : "Add Header", systemImage: "plus")
        }
    }

    private func remove(_ id: UUID) { draft.values.removeAll { $0.id == id } }

    private func save() async {
        do {
            try await MCPServerEditorLogic.save(draft: draft, secrets: store.mcpSecrets) { config in
                try await store.mcpRegistry.upsert(config)
            }
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

/// One environment variable / header row.
///
/// Exists because of a swift-frontend crash on the pinned 6.4 snapshot: a `ForEach($binding)` body
/// written with the `$row` binding shorthand asserts "LocalDiscriminator is set multiple times" as
/// soon as that body contains *any* closure — a button action, or even a bare function reference
/// passed as an argument, which the type checker wraps in an implicit one. Reduced against the
/// snapshot: the shorthand is the trigger (`{ row in }` with the same nested closures compiles),
/// and it fires at `-Onone` as well as `-O`.
///
/// So the sheet's `ForEach` binds `row` the long way and hands the `Binding` down here, where the
/// row's own closures sit in an ordinary `body` and the shorthand's `$row` is just this view's
/// projected value. Deletion arrives as a function rather than a closure literal for the same
/// reason.
private struct MCPServerValueRow: View {
    @Binding var row: MCPServerDraft.Value
    let transport: MCPServerDraft.Transport
    let remove: (UUID) -> Void

    var body: some View {
        HStack {
            TextField(transport == .stdio ? "NAME" : "Header", text: $row.key)
            if row.isSecret, row.secretRef != nil {
                Text("••••").foregroundStyle(.secondary)
                Button("Replace") { row.secretRef = nil }
            } else if row.isSecret {
                SecureField("Secret", text: $row.text)
            } else { TextField("Value", text: $row.text) }
            Toggle("Secret", isOn: $row.isSecret).labelsHidden()
            Button(role: .destructive) { remove(row.id) } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
        }
    }
}
