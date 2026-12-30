import Foundation

enum Log {
    private static let queue = DispatchQueue(label: "com.tinydive.logger", qos: .utility)
    private static let maxBytes: UInt64 = 5 * 1024 * 1024
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = .current
        return f
    }()

    static func info(_ message: String) {
        write(category: "INFO", message: message)
    }

    static func action(_ tool: String, detail: String) {
        write(category: "ACTION", message: "\(tool) \(detail)")
    }

    static func safety(_ message: String) {
        write(category: "SAFETY", message: message)
    }

    static func killSwitch(_ message: String) {
        write(category: "KILL_SWITCH", message: message)
    }

    static func error(_ message: String) {
        write(category: "ERROR", message: message)
    }

    private static func write(category: String, message: String) {
        let ts = formatter.string(from: Date())
        let clean = message.replacingOccurrences(of: "\n", with: "\\n")
        let line = "[\(ts)] [\(category)] \(clean)\n"
        queue.async {
            try? TinyDivePaths.ensureDirectories()
            let url = TinyDivePaths.logFileURL
            let fm = FileManager.default
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? UInt64,
               size > maxBytes
            {
                let rotated = url.deletingPathExtension().appendingPathExtension("old.log")
                try? fm.removeItem(at: rotated)
                try? fm.moveItem(at: url, to: rotated)
            }
            guard let data = line.data(using: .utf8) else { return }
            if fm.fileExists(atPath: url.path) {
                if let fh = try? FileHandle(forWritingTo: url) {
                    defer { try? fh.close() }
                    _ = try? fh.seekToEnd()
                    try? fh.write(contentsOf: data)
                }
            } else {
                try? data.write(to: url, options: .atomic)
            }
        }
    }
}
