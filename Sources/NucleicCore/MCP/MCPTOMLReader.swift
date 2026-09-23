import Foundation

public enum MCPTOMLReaderError: Error, Sendable, Equatable, CustomStringConvertible {
    case malformedLine(Int, String)
    case malformedHeader(Int, String)
    case invalidValue(Int, String)
    case conflictingKey(Int, String)

    public var description: String {
        switch self {
        case .malformedLine(let line, let text):
            return "Malformed TOML on line \(line): \(text)"
        case .malformedHeader(let line, let text):
            return "Malformed TOML table header on line \(line): \(text)"
        case .invalidValue(let line, let text):
            return "Unsupported TOML value on line \(line): \(text)"
        case .conflictingKey(let line, let key):
            return "TOML key conflicts with an existing value on line \(line): \(key)"
        }
    }
}

/// What the reader understood, plus the line-numbered diagnostics for everything it had to drop.
public struct MCPTOMLDocument: Sendable, Equatable {
    public var values: [String: JSONValue]
    public var warnings: [String]

    public init(values: [String: JSONValue] = [:], warnings: [String] = []) {
        self.values = values
        self.warnings = warnings
    }
}

/// The dependency-free TOML subset needed to read Codex MCP configuration.
public enum MCPTOMLReader: Sendable {
    private static let mcpServersKey = "mcp_servers"

    /// Convenience wrapper for callers that only want the values.
    public static func parse(_ text: String) throws -> [String: JSONValue] {
        parseLenient(text).values
    }

    /// Reads whatever it can understand.
    ///
    /// `~/.codex/config.toml` is Codex's file, not ours: it legitimately contains TOML this reader
    /// does not model — floats, offset date-times, array tables, multi-line strings — and one such
    /// value must never cost the user every MCP server in the file. So an unrecognised scalar is
    /// kept verbatim as a string, an array table or an unreadable line is skipped, and multi-line
    /// strings and bracket values that span lines are consumed rather than mistaken for keys.
    ///
    /// Only drops that can affect `mcp_servers` are reported: a warning about an unrelated part of
    /// Codex's own configuration is noise the user cannot act on from Nucleic.
    public static func parseLenient(_ text: String) -> MCPTOMLDocument {
        var root: [String: JSONValue] = [:]
        var warnings: [String] = []
        var tablePath: [String] = []
        var skippingTable = false

        let lines = text.split(
            omittingEmptySubsequences: false, whereSeparator: \Character.isNewline
        ).map(String.init)
        var cursor = 0

        func note(_ error: MCPTOMLReaderError, context: String) {
            guard tablePath.first == mcpServersKey || context.contains(mcpServersKey) else { return }
            warnings.append(error.description)
        }

        while cursor < lines.count {
            let lineNumber = cursor + 1
            let line = stripComment(lines[cursor]).trimmingCharacters(in: .whitespaces)
            cursor += 1
            guard !line.isEmpty else { continue }

            if line.hasPrefix("[[") {
                // An array table cannot describe an MCP server, and Codex uses them for its own
                // settings, so skip the table instead of folding its keys into the previous one.
                // The path is cleared too: the header replaces whatever table was open, so only the
                // header's own text decides whether a drop here is worth telling the user about.
                skippingTable = true
                tablePath = []
                guard line.hasSuffix("]]"), line.count >= 4 else {
                    note(.malformedHeader(lineNumber, line), context: line)
                    continue
                }
                note(.invalidValue(lineNumber, line), context: line)
                continue
            }
            if line.hasPrefix("[") {
                skippingTable = false
                guard line.hasSuffix("]"), line.count >= 3,
                    let path = try? parseKeyPath(String(line.dropFirst().dropLast())),
                    !path.isEmpty
                else {
                    note(.malformedHeader(lineNumber, line), context: line)
                    // Which table the following keys belong to is now unknown, so drop them rather
                    // than filing them under the previous header.
                    tablePath = []
                    skippingTable = true
                    continue
                }
                tablePath = path
                do {
                    try ensureTable(path: path, in: &root, line: lineNumber)
                } catch {
                    if let error = error as? MCPTOMLReaderError { note(error, context: line) }
                    skippingTable = true
                }
                continue
            }
            guard !skippingTable else { continue }

            guard let equals = topLevelEquals(in: line) else {
                note(.malformedLine(lineNumber, line), context: line)
                continue
            }
            let rawKey = String(line[..<equals]).trimmingCharacters(in: .whitespaces)
            var rawValue = String(line[line.index(after: equals)...])
                .trimmingCharacters(in: .whitespaces)

            if let delimiter = multiLineDelimiter(rawValue) {
                var body = [String(rawValue.dropFirst(3))]
                var closed = false
                while cursor < lines.count {
                    let next = lines[cursor]
                    cursor += 1
                    if let close = next.range(of: delimiter) {
                        body.append(String(next[..<close.lowerBound]))
                        closed = true
                        break
                    }
                    body.append(next)
                }
                guard closed else {
                    note(.invalidValue(lineNumber, rawValue), context: rawKey)
                    continue
                }
                var joined = body.joined(separator: "\n")
                // TOML drops the newline immediately after the opening delimiter.
                if joined.hasPrefix("\n") { joined.removeFirst() }
                assign(.string(joined), key: rawKey, tablePath: tablePath, line: lineNumber,
                    into: &root, note: note)
                continue
            }

            // A value whose brackets or quotes do not close on this line continues onto the next
            // ones — multi-line `args = [ … ]` is ordinary TOML.
            if isUnbalanced(rawValue) {
                var probe = cursor
                var combined = rawValue
                while probe < lines.count, probe - cursor < 200 {
                    combined += " "
                        + stripComment(lines[probe]).trimmingCharacters(in: .whitespaces)
                    probe += 1
                    if !isUnbalanced(combined) {
                        rawValue = combined
                        cursor = probe
                        break
                    }
                }
            }

            guard !rawValue.isEmpty else {
                note(.malformedLine(lineNumber, line), context: rawKey)
                continue
            }
            var parser = ValueParser(rawValue)
            let value: JSONValue
            do {
                value = try parser.parseValue()
                try parser.requireEnd()
            } catch {
                note(.invalidValue(lineNumber, rawValue), context: rawKey)
                continue
            }
            assign(value, key: rawKey, tablePath: tablePath, line: lineNumber, into: &root,
                note: note)
        }
        return MCPTOMLDocument(values: root, warnings: warnings)
    }

    private static func assign(
        _ value: JSONValue,
        key rawKey: String,
        tablePath: [String],
        line: Int,
        into root: inout [String: JSONValue],
        note: (MCPTOMLReaderError, String) -> Void
    ) {
        guard let keyPath = try? parseKeyPath(rawKey), !keyPath.isEmpty else {
            note(.malformedLine(line, rawKey), rawKey)
            return
        }
        do {
            try set(value, path: tablePath + keyPath, in: &root, line: line)
        } catch {
            if let error = error as? MCPTOMLReaderError { note(error, rawKey) }
        }
    }

    /// The opening delimiter of a multi-line string, when the value starts one that this line does
    /// not also close.
    private static func multiLineDelimiter(_ value: String) -> String? {
        for delimiter in ["\"\"\"", "'''"] where value.hasPrefix(delimiter) {
            if value.dropFirst(3).range(of: delimiter) == nil { return delimiter }
        }
        return nil
    }

    /// True when the text leaves a bracket, brace or quote open, i.e. the value continues.
    private static func isUnbalanced(_ text: String) -> Bool {
        var basic = false
        var literal = false
        var escaped = false
        var depth = 0
        for character in text {
            if basic {
                if escaped { escaped = false; continue }
                if character == "\\" { escaped = true } else if character == "\"" { basic = false }
                continue
            }
            if literal {
                if character == "'" { literal = false }
                continue
            }
            switch character {
            case "\"": basic = true
            case "'": literal = true
            case "[", "{": depth += 1
            case "]", "}": depth -= 1
            default: break
            }
        }
        return depth > 0 || basic || literal
    }

    private static func stripComment(_ line: String) -> String {
        var basic = false
        var literal = false
        var escaped = false
        for index in line.indices {
            let character = line[index]
            if basic {
                if escaped { escaped = false; continue }
                if character == "\\" { escaped = true; continue }
                if character == "\"" { basic = false }
            } else if literal {
                if character == "'" { literal = false }
            } else {
                if character == "\"" { basic = true }
                else if character == "'" { literal = true }
                else if character == "#" { return String(line[..<index]) }
            }
        }
        return line
    }

    private static func topLevelEquals(in line: String) -> String.Index? {
        var basic = false
        var literal = false
        var escaped = false
        var brackets = 0
        var braces = 0
        for index in line.indices {
            let character = line[index]
            if basic {
                if escaped { escaped = false; continue }
                if character == "\\" { escaped = true }
                else if character == "\"" { basic = false }
                continue
            }
            if literal {
                if character == "'" { literal = false }
                continue
            }
            switch character {
            case "\"": basic = true
            case "'": literal = true
            case "[": brackets += 1
            case "]": brackets -= 1
            case "{": braces += 1
            case "}": braces -= 1
            case "=" where brackets == 0 && braces == 0: return index
            default: break
            }
        }
        return nil
    }

    private static func parseKeyPath(_ text: String) throws -> [String] {
        var parser = KeyParser(text)
        let result = try parser.parse()
        guard result.allSatisfy({ !$0.isEmpty }) else { throw ParseFailure.invalid }
        return result
    }

    private static func ensureTable(
        path: [String], in object: inout [String: JSONValue], line: Int
    ) throws {
        guard let first = path.first else { return }
        if path.count == 1 {
            if let existing = object[first], existing.objectValue == nil {
                throw MCPTOMLReaderError.conflictingKey(line, first)
            }
            if object[first] == nil { object[first] = .object([:]) }
            return
        }
        var child = object[first]?.objectValue ?? [:]
        if let existing = object[first], existing.objectValue == nil {
            throw MCPTOMLReaderError.conflictingKey(line, first)
        }
        try ensureTable(path: Array(path.dropFirst()), in: &child, line: line)
        object[first] = .object(child)
    }

    private static func set(
        _ value: JSONValue, path: [String], in object: inout [String: JSONValue], line: Int
    ) throws {
        guard let first = path.first else {
            throw MCPTOMLReaderError.malformedLine(line, "empty key")
        }
        if path.count == 1 {
            guard object[first] == nil else {
                throw MCPTOMLReaderError.conflictingKey(line, first)
            }
            object[first] = value
            return
        }
        if let existing = object[first], existing.objectValue == nil {
            throw MCPTOMLReaderError.conflictingKey(line, first)
        }
        var child = object[first]?.objectValue ?? [:]
        try set(value, path: Array(path.dropFirst()), in: &child, line: line)
        object[first] = .object(child)
    }

    private enum ParseFailure: Error { case invalid }

    private struct KeyParser {
        private let characters: [Character]
        private var index = 0

        init(_ text: String) { characters = Array(text) }

        mutating func parse() throws -> [String] {
            var result: [String] = []
            while true {
                skipWhitespace()
                guard index < characters.count else { break }
                result.append(try parseKey())
                skipWhitespace()
                guard index < characters.count else { break }
                guard characters[index] == "." else { throw ParseFailure.invalid }
                index += 1
            }
            return result
        }

        private mutating func parseKey() throws -> String {
            guard index < characters.count else { throw ParseFailure.invalid }
            if characters[index] == "\"" { return try parseQuoted(basic: true) }
            if characters[index] == "'" { return try parseQuoted(basic: false) }
            let start = index
            while index < characters.count {
                let c = characters[index]
                guard c.isLetter || c.isNumber || c == "_" || c == "-" else { break }
                index += 1
            }
            guard index > start else { throw ParseFailure.invalid }
            return String(characters[start..<index])
        }

        private mutating func parseQuoted(basic: Bool) throws -> String {
            let quote: Character = basic ? "\"" : "'"
            index += 1
            var value = ""
            while index < characters.count {
                let c = characters[index]
                index += 1
                if c == quote { return value }
                if basic && c == "\\" {
                    guard index < characters.count else { throw ParseFailure.invalid }
                    value.append(try escaped(characters[index]))
                    index += 1
                } else {
                    value.append(c)
                }
            }
            throw ParseFailure.invalid
        }

        private func escaped(_ character: Character) throws -> Character {
            switch character {
            case "\"": return "\""
            case "\\": return "\\"
            case "n": return "\n"
            case "r": return "\r"
            case "t": return "\t"
            case "b": return "\u{8}"
            case "f": return "\u{c}"
            default: throw ParseFailure.invalid
            }
        }

        private mutating func skipWhitespace() {
            while index < characters.count && characters[index].isWhitespace { index += 1 }
        }
    }

    private struct ValueParser {
        private let characters: [Character]
        private var index = 0

        init(_ text: String) { characters = Array(text) }

        mutating func parseValue() throws -> JSONValue {
            skipWhitespace()
            guard index < characters.count else { throw ParseFailure.invalid }
            switch characters[index] {
            case "\"": return .string(try parseBasicString())
            case "'": return .string(try parseLiteralString())
            case "[": return try parseArray()
            case "{": return try parseInlineTable()
            default: return try parseScalar()
            }
        }

        mutating func requireEnd() throws {
            skipWhitespace()
            guard index == characters.count else { throw ParseFailure.invalid }
        }

        private mutating func parseBasicString() throws -> String {
            index += 1
            var value = ""
            while index < characters.count {
                let character = characters[index]
                index += 1
                if character == "\"" { return value }
                guard character == "\\" else { value.append(character); continue }
                guard index < characters.count else { throw ParseFailure.invalid }
                let escape = characters[index]
                index += 1
                switch escape {
                case "\"": value.append("\"")
                case "\\": value.append("\\")
                case "b": value.append("\u{8}")
                case "t": value.append("\t")
                case "n": value.append("\n")
                case "f": value.append("\u{c}")
                case "r": value.append("\r")
                case "u": value.append(try parseUnicode(digits: 4))
                case "U": value.append(try parseUnicode(digits: 8))
                default: throw ParseFailure.invalid
                }
            }
            throw ParseFailure.invalid
        }

        private mutating func parseUnicode(digits: Int) throws -> Character {
            guard index + digits <= characters.count else { throw ParseFailure.invalid }
            let raw = String(characters[index..<(index + digits)])
            index += digits
            guard let value = UInt32(raw, radix: 16), let scalar = Unicode.Scalar(value) else {
                throw ParseFailure.invalid
            }
            return Character(scalar)
        }

        private mutating func parseLiteralString() throws -> String {
            index += 1
            let start = index
            while index < characters.count && characters[index] != "'" { index += 1 }
            guard index < characters.count else { throw ParseFailure.invalid }
            let value = String(characters[start..<index])
            index += 1
            return value
        }

        private mutating func parseArray() throws -> JSONValue {
            index += 1
            var values: [JSONValue] = []
            skipWhitespace()
            if consume("]") { return .array(values) }
            while true {
                values.append(try parseValue())
                skipWhitespace()
                if consume("]") { return .array(values) }
                guard consume(",") else { throw ParseFailure.invalid }
                skipWhitespace()
                if consume("]") { return .array(values) }
            }
        }

        private mutating func parseInlineTable() throws -> JSONValue {
            index += 1
            var values: [String: JSONValue] = [:]
            skipWhitespace()
            if consume("}") { return .object(values) }
            while true {
                let start = index
                var basic = false
                var literal = false
                while index < characters.count {
                    let character = characters[index]
                    if !literal && character == "\"" { basic.toggle() }
                    else if !basic && character == "'" { literal.toggle() }
                    else if !basic && !literal && character == "=" { break }
                    index += 1
                }
                guard index < characters.count else { throw ParseFailure.invalid }
                let keyText = String(characters[start..<index])
                index += 1
                var keyParser = KeyParser(keyText)
                let path = try keyParser.parse()
                guard path.count == 1, values[path[0]] == nil else {
                    throw ParseFailure.invalid
                }
                values[path[0]] = try parseValue()
                skipWhitespace()
                if consume("}") { return .object(values) }
                guard consume(",") else { throw ParseFailure.invalid }
                skipWhitespace()
            }
        }

        private mutating func parseScalar() throws -> JSONValue {
            let start = index
            while index < characters.count,
                !characters[index].isWhitespace,
                characters[index] != ",",
                characters[index] != "]",
                characters[index] != "}"
            {
                index += 1
            }
            let token = String(characters[start..<index])
            guard !token.isEmpty else { throw ParseFailure.invalid }
            if token == "true" { return .bool(true) }
            if token == "false" { return .bool(false) }
            let normalized = token.replacingOccurrences(of: "_", with: "")
            if let integer = Int64(normalized) { return .number(Double(integer)) }
            if let double = Double(normalized), double.isFinite,
                normalized.allSatisfy({ $0.isNumber || "+-.eE".contains($0) })
            {
                return .number(double)
            }
            // A date-time, `inf`, or any other bare token from a part of TOML we do not model:
            // keep it verbatim so one unmodelled value cannot cost the caller the whole file.
            return .string(token)
        }

        private mutating func skipWhitespace() {
            while index < characters.count && characters[index].isWhitespace { index += 1 }
        }

        private mutating func consume(_ character: Character) -> Bool {
            guard index < characters.count, characters[index] == character else { return false }
            index += 1
            return true
        }
    }
}
