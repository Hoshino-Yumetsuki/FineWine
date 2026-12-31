import Foundation

/// One change to a prefix's registry.
public struct RegistryEdit: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case setString(String)
        case setDWord(UInt32)
        case setBinary([UInt8])
        /// A REG_MULTI_SZ: a list of strings.
        case setMultiString([String])
        case deleteValue
        case deleteKey
    }

    /// Full key path with the long root name, e.g. `HKEY_CURRENT_USER\Software\Wine`.
    public let key: String
    /// The value name; `nil` is the key's default value. Ignored for `.deleteKey`.
    public let name: String?
    public let action: Action

    public init(key: String, name: String?, action: Action) {
        self.key = key
        self.name = name
        self.action = action
    }

    public static func string(_ key: String, _ name: String, _ value: String) -> RegistryEdit {
        RegistryEdit(key: key, name: name, action: .setString(value))
    }
    public static func dword(_ key: String, _ name: String, _ value: UInt32) -> RegistryEdit {
        RegistryEdit(key: key, name: name, action: .setDWord(value))
    }
    public static func binary(_ key: String, _ name: String, _ value: [UInt8]) -> RegistryEdit {
        RegistryEdit(key: key, name: name, action: .setBinary(value))
    }
    public static func multiString(_ key: String, _ name: String, _ values: [String]) -> RegistryEdit {
        RegistryEdit(key: key, name: name, action: .setMultiString(values))
    }
    public static func delete(_ key: String, _ name: String) -> RegistryEdit {
        RegistryEdit(key: key, name: name, action: .deleteValue)
    }
}

/// Renders edits as a `.reg` file that `regedit /S` imports.
public enum RegistryFile {
    public static let header = "Windows Registry Editor Version 5.00"

    /// The file's text. Edits are grouped by key in first-seen order; a later edit to the same
    /// value wins, as it would if the lines were imported in sequence.
    public static func render(_ edits: [RegistryEdit]) -> String {
        var order: [String] = []
        var groups: [String: [RegistryEdit]] = [:]
        for edit in edits {
            if groups[edit.key] == nil { order.append(edit.key) }
            groups[edit.key, default: []].append(edit)
        }
        var out = header + "\r\n"
        for key in order {
            let group = groups[key] ?? []
            if group.contains(where: { $0.action == .deleteKey }) {
                out += "\r\n[-\(key)]\r\n"
                continue
            }
            out += "\r\n[\(key)]\r\n"
            for edit in group {
                let name = edit.name.map { "\"\(escape($0))\"" } ?? "@"
                switch edit.action {
                case .setString(let value): out += "\(name)=\"\(escape(value))\"\r\n"
                case .setDWord(let value): out += "\(name)=dword:\(String(format: "%08x", value))\r\n"
                case .setBinary(let bytes):
                    out += "\(name)=hex:" + bytes.map { String(format: "%02x", $0) }.joined(separator: ",") + "\r\n"
                case .setMultiString(let values):
                    // hex(7): each string in UTF-16LE with its terminating zero, then one more zero
                    var bytes: [UInt8] = []
                    for value in values {
                        for unit in value.utf16 { bytes += [UInt8(unit & 0xFF), UInt8(unit >> 8)] }
                        bytes += [0, 0]
                    }
                    bytes += [0, 0]
                    out += "\(name)=hex(7):" + bytes.map { String(format: "%02x", $0) }.joined(separator: ",") + "\r\n"
                case .deleteValue: out += "\(name)=-\r\n"
                case .deleteKey: break
                }
            }
        }
        return out
    }

    /// UTF-16LE with a byte-order mark, which is what regedit expects for a version 5 file and
    /// what keeps non-ASCII values intact.
    public static func data(_ edits: [RegistryEdit]) -> Data {
        var data = Data([0xFF, 0xFE])
        data.append(render(edits).data(using: .utf16LittleEndian) ?? Data())
        return data
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}

/// Reads the registry files Wine keeps in a prefix (`user.reg`, `system.reg`). Only string and
/// dword values are decoded; that covers every setting FineWine shows.
public struct WineRegistryReader: Sendable {
    public enum Value: Equatable, Sendable {
        case string(String)
        case dword(UInt32)
        case other(String)
    }

    /// Lower-cased key path (single backslashes) → lower-cased value name → value. The default
    /// value is stored under `@`.
    private var keys: [String: [String: Value]] = [:]

    public init(text: String) {
        var current: String?
        for rawLine in text.split(omittingEmptySubsequences: true, whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            readLine(rawLine, current: &current)
        }
    }

    public init(contentsOf url: URL) throws {
        let data = try Data(contentsOf: url)
        self.init(text: String(decoding: data, as: UTF8.self))
    }

    /// Read just the named values in each key. An empty set requests the whole key.
    init(contentsOf url: URL, selecting fields: [String: Set<String>]) throws {
        var selection: [String: Set<String>] = [:]
        var widths: Set<Int> = []
        for (path, names) in fields {
            let key = path.lowercased()
            selection[key] = Set(names.map { $0.lowercased() })
            widths.insert(key.utf8.reduce(0) { $0 + ($1 == UInt8(ascii: "\\") ? 0 : 1) })
        }

        let data = try Data(contentsOf: url)
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var current: String?
            var remaining = bytes[...]
            while !remaining.isEmpty {
                let end = remaining.firstIndex(of: 10) ?? remaining.endIndex
                var line = remaining[..<end].drop { $0 == 32 || $0 == 9 }
                remaining = remaining[end...].dropFirst()
                guard let first = line.first else { continue }
                // Even a selected key can contain large blobs. If the first '=' is inside
                // a quoted name, splitNameValue fails and the full line is parsed below.
                if let current, let names = selection[current], !names.isEmpty,
                   first == UInt8(ascii: "\"") || first == UInt8(ascii: "@"),
                   let separator = line.firstIndex(of: UInt8(ascii: "=")),
                   let (name, _) = Self.splitNameValue(String(decoding: line[...separator], as: UTF8.self)),
                   !names.contains(name.lowercased()) { continue }
                if first == UInt8(ascii: "[") {
                    if !Self.couldMatch(line, widths: widths) {
                        current = nil
                        continue
                    }
                } else if current == nil && first < 128 {
                    continue
                }
                if end != bytes.endIndex && line.last == 13 { line = line.dropLast() }
                let text = String(decoding: line, as: UTF8.self)
                readLine(text[...], current: &current, selection: selection)
            }
        }
    }

    // For ASCII keys, unescaping preserves the number of non-backslash bytes. Reject most
    // headers without allocating strings. Leave Unicode, including whitespace, to the parser.
    private static func couldMatch(_ line: Slice<UnsafeRawBufferPointer>, widths: Set<Int>) -> Bool {
        var width = 0
        var keyWidth = -1
        for byte in line.dropFirst() {
            if byte >= 128 { return true }
            if byte == UInt8(ascii: "]") { keyWidth = width }
            if byte != UInt8(ascii: "\\") { width += 1 }
        }
        return widths.contains(keyWidth)
    }

    private mutating func readLine(_ rawLine: Substring, current: inout String?,
                                   selection: [String: Set<String>]? = nil) {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("[") {
            current = nil
            guard let close = line.lastIndex(of: "]") else { return }
            let raw = String(line[line.index(after: line.startIndex)..<close])
            let key = Self.unescape(raw).lowercased()
            if let selection, selection[key] == nil { return }
            current = key
            if keys[key] == nil { keys[key] = [:] }
        } else if let key = current, line.hasPrefix("\"") || line.hasPrefix("@") {
            guard let (name, rest) = Self.splitNameValue(line) else { return }
            let field = name.lowercased()
            if let names = selection?[key], !names.isEmpty, !names.contains(field) { return }
            keys[key, default: [:]][field] = Self.parseValue(String(rest))
        }
    }

    /// `key` is relative to the hive the file holds, e.g. `Software\Wine\DllOverrides`.
    public func value(key: String, name: String?) -> Value? {
        keys[key.lowercased()]?[(name ?? "@").lowercased()]
    }

    public func string(key: String, name: String?) -> String? {
        if case .string(let s) = value(key: key, name: name) { return s }
        return nil
    }

    public func dword(key: String, name: String?) -> UInt32? {
        if case .dword(let d) = value(key: key, name: name) { return d }
        return nil
    }

    /// Every value under `key`, with names as stored (lower-cased).
    public func values(key: String) -> [String: Value] {
        keys[key.lowercased()] ?? [:]
    }

    public func hasKey(_ key: String) -> Bool { keys[key.lowercased()] != nil }

    private static func splitNameValue(_ line: String) -> (String, Substring)? {
        if line.hasPrefix("@=") { return ("@", line.dropFirst(2)) }
        // Find the closing quote of the name, skipping escaped characters.
        var index = line.index(after: line.startIndex)
        var name = ""
        while index < line.endIndex {
            let ch = line[index]
            if ch == "\\" {
                let next = line.index(after: index)
                guard next < line.endIndex else { return nil }
                name.append(line[next])
                index = line.index(after: next)
                continue
            }
            if ch == "\"" { break }
            name.append(ch)
            index = line.index(after: index)
        }
        guard index < line.endIndex else { return nil }
        let afterQuote = line.index(after: index)
        guard afterQuote < line.endIndex, line[afterQuote] == "=" else { return nil }
        return (name, line[line.index(after: afterQuote)...])
    }

    private static func parseValue(_ text: String) -> Value {
        if text.hasPrefix("\""), text.count >= 2, text.hasSuffix("\"") {
            return .string(unescape(String(text.dropFirst().dropLast())))
        }
        if text.lowercased().hasPrefix("dword:"), let number = UInt32(text.dropFirst(6), radix: 16) {
            return .dword(number)
        }
        return .other(text)
    }

    private static func unescape(_ text: String) -> String {
        var out = ""
        var iterator = text.makeIterator()
        while let ch = iterator.next() {
            if ch == "\\", let next = iterator.next() {
                out.append(next == "n" ? "\n" : next)
            } else {
                out.append(ch)
            }
        }
        return out
    }
}
