import Foundation

enum TinyDivePaths {
    static var supportDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("TinyDive", isDirectory: true)
    }

    static var socketURL: URL {
        supportDir.appendingPathComponent("control.sock")
    }

    static var workspaceURL: URL {
        supportDir.appendingPathComponent("workspace", isDirectory: true)
    }

    static var logsDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs", isDirectory: true)
    }

    static var logFileURL: URL {
        logsDir.appendingPathComponent("TinyDive.log")
    }

    static var tinyDictateAppURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/TinyDictate.app")
    }

    static var tinyDictateModelsURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("TinyDictate/models", isDirectory: true)
    }

    static func ensureDirectories() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: supportDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: workspaceURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: logsDir, withIntermediateDirectories: true)
    }
}

enum AssistantStatusKind: String, Codable {
    case idle
    case listening
    case thinking
    case acting
    case done
    case stopped
    case error

    var label: String {
        switch self {
        case .idle: return "Ready"
        case .listening: return "Listening…"
        case .thinking: return "Thinking…"
        case .acting: return "Acting"
        case .done: return "Done"
        case .stopped: return "Stopped"
        case .error: return "Error"
        }
    }
}

enum VoiceLanguage: String, Codable, CaseIterable, Identifiable {
    case english = "en"
    case bengali = "bn"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .english: return "English"
        case .bengali: return "Bengali"
        }
    }

    var packId: String {
        switch self {
        case .english: return "en-ru-uk"
        case .bengali: return "bn"
        }
    }
}

enum BridgeArgValue: Codable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? c.decode(Double.self) {
            self = .number(n)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else {
            self = .null
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .number(let n): try c.encode(n)
        case .bool(let b): try c.encode(b)
        case .null: try c.encodeNil()
        }
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var doubleValue: Double? {
        if case .number(let n) = self { return n }
        if case .string(let s) = self { return Double(s) }
        return nil
    }

    var intValue: Int? {
        if let d = doubleValue { return Int(d.rounded()) }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }
}

struct BridgeRequest: Codable {
    let tool: String
    let arguments: [String: BridgeArgValue]
}

struct BridgeContentItem: Codable {
    let type: String // "text" or "image"
    let text: String?
    let data: String?
    let mimeType: String?

    static func text(_ value: String) -> BridgeContentItem {
        BridgeContentItem(type: "text", text: value, data: nil, mimeType: nil)
    }

    static func image(base64: String, mimeType: String) -> BridgeContentItem {
        BridgeContentItem(type: "image", text: nil, data: base64, mimeType: mimeType)
    }
}

struct BridgeResponse: Codable {
    let ok: Bool
    let content: [BridgeContentItem]
    let isError: Bool

    static func success(_ items: [BridgeContentItem]) -> BridgeResponse {
        BridgeResponse(ok: true, content: items, isError: false)
    }

    static func text(_ message: String) -> BridgeResponse {
        BridgeResponse(ok: true, content: [.text(message)], isError: false)
    }

    static func error(_ message: String) -> BridgeResponse {
        BridgeResponse(ok: false, content: [.text(message)], isError: true)
    }
}

struct ShortcutModifiers: OptionSet, Codable, Hashable {
    let rawValue: Int

    static let control = ShortcutModifiers(rawValue: 1 << 0)
    static let option  = ShortcutModifiers(rawValue: 1 << 1)
    static let shift   = ShortcutModifiers(rawValue: 1 << 2)
    static let command = ShortcutModifiers(rawValue: 1 << 3)
    static let fn      = ShortcutModifiers(rawValue: 1 << 4)

    var withoutFn: ShortcutModifiers { subtracting(.fn) }

    var displayNames: [String] {
        var parts: [String] = []
        if contains(.control) { parts.append("Control") }
        if contains(.option) { parts.append("Option") }
        if contains(.shift) { parts.append("Shift") }
        if contains(.command) { parts.append("Command") }
        if contains(.fn) { parts.append("Fn") }
        return parts
    }

    var carbonFlags: UInt32 {
        var flags: UInt32 = 0
        if contains(.control) { flags |= 1 << 12 } // controlKey
        if contains(.option)  { flags |= 1 << 11 } // optionKey
        if contains(.shift)   { flags |= 1 << 9 }  // shiftKey
        if contains(.command) { flags |= 1 << 8 }  // cmdKey
        return flags
    }
}

struct ShortcutSpec: Codable, Equatable, Hashable {
    enum Kind: String, Codable {
        case singleModifier
        case modifierCombo
        case key
    }

    var kind: Kind
    var keyCode: Int64?
    var modifiers: ShortcutModifiers

    static let optionSpace = ShortcutSpec(kind: .key, keyCode: 49, modifiers: [.option])

    var displayName: String {
        switch kind {
        case .singleModifier:
            return Self.modifierKeyName(keyCode) ?? modifiers.displayNames.first ?? "Unknown"
        case .modifierCombo:
            return modifiers.displayNames.joined(separator: " + ")
        case .key:
            var parts = modifiers.withoutFn.displayNames
            parts.append(Self.keyCodeName(keyCode))
            return parts.joined(separator: " + ")
        }
    }

    var compactSymbols: String {
        var s = ""
        if modifiers.contains(.control) { s += "⌃" }
        if modifiers.contains(.option)  { s += "⌥" }
        if modifiers.contains(.shift)   { s += "⇧" }
        if modifiers.contains(.command) { s += "⌘" }
        if kind == .singleModifier {
            if let name = Self.modifierKeyName(keyCode) { return name }
            return s
        }
        if kind == .modifierCombo { return s }
        return s + Self.keyCodeShortName(keyCode)
    }

    static func modifierKeyName(_ code: Int64?) -> String? {
        guard let code else { return nil }
        switch code {
        case 54: return "Right Command"
        case 55: return "Left Command"
        case 56: return "Left Shift"
        case 60: return "Right Shift"
        case 58: return "Left Option"
        case 61: return "Right Option"
        case 59: return "Left Control"
        case 62: return "Right Control"
        case 63: return "Fn"
        default: return nil
        }
    }

    static func keyCodeShortName(_ code: Int64?) -> String {
        let name = keyCodeName(code)
        return name == "Space" ? "Space" : name
    }

    static func keyCodeName(_ code: Int64?) -> String {
        guard let code else { return "Unknown" }
        let table: [Int64: String] = [
            0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V",
            11: "B", 12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T",
            18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9",
            26: "7", 27: "-", 28: "8", 29: "0", 30: "]", 31: "O", 32: "U", 33: "[",
            34: "I", 35: "P", 36: "Return", 37: "L", 38: "J", 39: "'", 40: "K", 41: ";",
            42: "\\", 43: ",", 44: "/", 45: "N", 46: "M", 47: ".", 48: "Tab", 49: "Space",
            50: "`", 51: "Delete", 53: "Escape",
            96: "F5", 97: "F6", 98: "F7", 99: "F3", 100: "F8", 101: "F9", 103: "F11",
            105: "F13", 106: "F16", 107: "F14", 109: "F10", 111: "F12", 113: "F15",
            118: "F4", 120: "F2", 122: "F1",
            64: "F17", 79: "F18", 80: "F19", 90: "F20",
            123: "Left", 124: "Right", 125: "Down", 126: "Up",
        ]
        return table[code] ?? "Key \(code)"
    }
}
