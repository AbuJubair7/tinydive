import Darwin
import Foundation

// Zero-dependency stdio MCP server for TinyDive.
// Forwards all tool invocations to TinyDive.app over a mode-0600 Unix domain socket
// (no TCP ports, no network exposure, single macOS TCC permission target).

private let supportedTools: [[String: Any]] = [
    [
        "name": "show_response",
        "description": "Display a response or summary message in the user's floating TinyDive window. Use this to answer questions, report progress summaries, or ask the user for confirmation before irreversible/outward-facing actions.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "text": ["type": "string", "description": "Plain text or concise markdown to show in the floating window."],
                "append": ["type": "boolean", "description": "If true, appends to the current assistant message instead of replacing it."],
            ],
            "required": ["text"],
        ],
    ],
    [
        "name": "show_status",
        "description": "Update the live status indicator line in the floating TinyDive window (e.g., thinking, acting with plain words like 'Opening Notes' or 'Clicking Save', done, error).",
        "inputSchema": [
            "type": "object",
            "properties": [
                "state": [
                    "type": "string",
                    "enum": ["idle", "listening", "thinking", "acting", "done", "error"],
                    "description": "Status state.",
                ],
                "message": ["type": "string", "description": "Short plain-language description of the current step."],
            ],
            "required": ["state", "message"],
        ],
    ],
    [
        "name": "screenshot",
        "description": "Capture the full screen or a named window, downscaled to max 1280 px wide, returned as a JPEG image plus logical screen coordinate dimensions. Prefer accessibility_tree first when possible; use screenshot for visual layout or web content.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "window_title": ["type": "string", "description": "Optional substring of a window title to capture instead of the full screen."],
                "app_name": ["type": "string", "description": "Optional application name owning the window to capture."],
                "grid": ["type": "boolean", "description": "Optional. If true, overlays a faint numbered 100 px coordinate grid on the screenshot for accurate pixel clicks."],
            ],
        ],
    ],
    [
        "name": "accessibility_tree",
        "description": "Return UI elements of the frontmost external app with roles, titles/labels/values, positions, and click centers via the macOS Accessibility API. Cheaper and more accurate than screenshots; prefer this before taking screenshots.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "max_depth": ["type": "integer", "description": "Maximum tree depth to traverse (default 6, max 12)."],
                "max_elements": ["type": "integer", "description": "Maximum UI elements to return (default 180, max 400)."],
            ],
        ],
    ],
    [
        "name": "click",
        "description": "Left-click at screen logical coordinates (x, y).",
        "inputSchema": [
            "type": "object",
            "properties": [
                "x": ["type": "number", "description": "Logical X coordinate (points from left of main screen)."],
                "y": ["type": "number", "description": "Logical Y coordinate (points from top of main screen)."],
            ],
            "required": ["x", "y"],
        ],
    ],
    [
        "name": "double_click",
        "description": "Double left-click at screen logical coordinates (x, y).",
        "inputSchema": [
            "type": "object",
            "properties": [
                "x": ["type": "number"],
                "y": ["type": "number"],
            ],
            "required": ["x", "y"],
        ],
    ],
    [
        "name": "right_click",
        "description": "Right-click (context click) at screen logical coordinates (x, y).",
        "inputSchema": [
            "type": "object",
            "properties": [
                "x": ["type": "number"],
                "y": ["type": "number"],
            ],
            "required": ["x", "y"],
        ],
    ],
    [
        "name": "type_text",
        "description": "Type Unicode text into the currently focused field. Never types into password fields (AXSecureTextField).",
        "inputSchema": [
            "type": "object",
            "properties": [
                "text": ["type": "string", "description": "Text to type."],
            ],
            "required": ["text"],
        ],
    ],
    [
        "name": "press_key",
        "description": "Press a single key or shortcut combination, e.g. 'Return', 'Escape', 'Tab', 'Space', 'Delete', 'Command + S', 'Command + L', 'Command + T'.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "key": ["type": "string", "description": "Key or modifier combination separated by '+'."],
            ],
            "required": ["key"],
        ],
    ],
    [
        "name": "scroll",
        "description": "Scroll up or down at an optional screen logical position (x, y).",
        "inputSchema": [
            "type": "object",
            "properties": [
                "direction": ["type": "string", "enum": ["up", "down"]],
                "amount": ["type": "integer", "description": "Lines to scroll (default 5, max 50)."],
                "x": ["type": "number", "description": "Optional logical X coordinate."],
                "y": ["type": "number", "description": "Optional logical Y coordinate."],
            ],
            "required": ["direction"],
        ],
    ],
    [
        "name": "open_app",
        "description": "Open or activate a macOS application by name (e.g. 'Notes', 'Safari', 'Finder', 'Music').",
        "inputSchema": [
            "type": "object",
            "properties": [
                "name": ["type": "string", "description": "Application name."],
            ],
            "required": ["name"],
        ],
    ],
    [
        "name": "run_applescript",
        "description": "Execute AppleScript for reliable automation of macOS apps like Finder, Notes, Safari, and Music. Dangerous actions (deleting files, sending Mail/Messages, Keychain/passwords, System Settings) are blocked by TinyDive's safety guard.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "script": ["type": "string", "description": "AppleScript source code."],
            ],
            "required": ["script"],
        ],
    ],
    [
        "name": "clipboard_read",
        "description": "Read the current plain-text content of the macOS clipboard.",
        "inputSchema": [
            "type": "object",
            "properties": [:] as [String: Any],
        ],
    ],
    [
        "name": "clipboard_write",
        "description": "Write plain text to the macOS clipboard.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "text": ["type": "string", "description": "Text to copy to clipboard."],
            ],
            "required": ["text"],
        ],
    ],
    [
        "name": "wait",
        "description": "Pause execution for a given number of milliseconds (0 to 30000). Interruptible immediately by the kill switch.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "milliseconds": ["type": "integer", "description": "Milliseconds to wait."],
            ],
            "required": ["milliseconds"],
        ],
    ],
]

private func convertArgs(_ raw: [String: Any]) -> [String: BridgeArgValue] {
    var out: [String: BridgeArgValue] = [:]
    for (k, v) in raw {
        if let b = v as? Bool {
            out[k] = .bool(b)
        } else if let n = v as? NSNumber {
            // Distinguish CFBoolean from numeric NSNumber.
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                out[k] = .bool(n.boolValue)
            } else {
                out[k] = .number(n.doubleValue)
            }
        } else if let s = v as? String {
            out[k] = .string(s)
        } else {
            out[k] = .null
        }
    }
    return out
}

private func sendToApp(_ request: BridgeRequest) -> BridgeResponse {
    let sockPath = TinyDivePaths.socketURL.path
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else {
        return .error("Failed to create Unix socket: \(String(cString: strerror(errno)))")
    }
    defer { close(fd) }

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let utf8 = Array(sockPath.utf8)
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    guard utf8.count < maxLen else {
        return .error("Socket path too long: \(sockPath)")
    }
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        for i in 0..<utf8.count {
            raw[i] = utf8[i]
        }
        raw[utf8.count] = 0
    }

    let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
    let connectRC = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            connect(fd, sockPtr, addrLen)
        }
    }
    guard connectRC == 0 else {
        return .error("TinyDive.app is not running (cannot connect to \(sockPath)). Launch ~/Applications/TinyDive.app first.")
    }

    guard var payload = try? JSONEncoder().encode(request) else {
        return .error("Failed to encode bridge request.")
    }
    payload.append(0x0A) // newline delimiter

    let writeOK = payload.withUnsafeBytes { raw -> Bool in
        guard let base = raw.baseAddress else { return false }
        var sent = 0
        while sent < payload.count {
            let n = write(fd, base.advanced(by: sent), payload.count - sent)
            if n <= 0 {
                if errno == EINTR { continue }
                return false
            }
            sent += n
        }
        return true
    }
    guard writeOK else {
        return .error("Failed to send request to TinyDive.app.")
    }

    // Read response line (screenshots can be several hundred KB base64).
    var buf = [UInt8](repeating: 0, count: 65536)
    var collected = Data()
    while true {
        let n = read(fd, &buf, buf.count)
        if n > 0 {
            if let nl = buf[0..<n].firstIndex(of: 0x0A) {
                collected.append(contentsOf: buf[0..<nl])
                break
            }
            collected.append(contentsOf: buf[0..<n])
        } else if n == 0 {
            break
        } else {
            if errno == EINTR { continue }
            return .error("Read error from TinyDive.app: \(String(cString: strerror(errno)))")
        }
    }

    guard !collected.isEmpty else {
        return .error("Empty response from TinyDive.app.")
    }
    guard let decoded = try? JSONDecoder().decode(BridgeResponse.self, from: collected) else {
        let snippet = String(data: collected.prefix(200), encoding: .utf8) ?? "<binary>"
        return .error("Invalid response from TinyDive.app: \(snippet)")
    }
    return decoded
}

private func writeJSONLine(_ obj: [String: Any]) {
    guard var data = try? JSONSerialization.data(withJSONObject: obj, options: []) else { return }
    data.append(0x0A)
    FileHandle.standardOutput.write(data)
}

private func writeRPCResult(id: Any, result: Any) {
    writeJSONLine(["jsonrpc": "2.0", "id": id, "result": result])
}

private func writeRPCError(id: Any, code: Int, message: String) {
    writeJSONLine(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
}

// Ensure stdout isn't buffered when piped by an MCP client.
setbuf(stdout, nil)
signal(SIGPIPE, SIG_IGN)

while let line = readLine(strippingNewline: true) {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { continue }
    guard let data = trimmed.data(using: .utf8),
          let msg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    else {
        continue
    }

    let method = msg["method"] as? String ?? ""
    let hasId = msg["id"] != nil && !(msg["id"] is NSNull)
    let id: Any = msg["id"] ?? NSNull()
    let params = msg["params"] as? [String: Any] ?? [:]

    switch method {
    case "initialize":
        let requestedVersion = (params["protocolVersion"] as? String) ?? "2024-11-05"
        let supportedVersion = ["2024-11-05", "2025-03-26", "2025-06-18"].contains(requestedVersion)
            ? requestedVersion : "2024-11-05"
        if hasId {
            writeRPCResult(id: id, result: [
                "protocolVersion": supportedVersion,
                "capabilities": [
                    "tools": ["listChanged": false],
                ],
                "serverInfo": [
                    "name": "tinydive",
                    "version": "0.1.0",
                ],
            ])
        }

    case "notifications/initialized", "notifications/cancelled":
        continue

    case "ping":
        if hasId {
            writeRPCResult(id: id, result: [:] as [String: Any])
        }

    case "tools/list":
        if hasId {
            writeRPCResult(id: id, result: ["tools": supportedTools])
        }

    case "tools/call":
        guard hasId else { continue }
        guard let name = params["name"] as? String else {
            writeRPCError(id: id, code: -32602, message: "Missing tool name")
            continue
        }
        let args = params["arguments"] as? [String: Any] ?? [:]
        let bridgeReq = BridgeRequest(tool: name, arguments: convertArgs(args))
        let bridgeResp = sendToApp(bridgeReq)

        let contentArray: [[String: Any]] = bridgeResp.content.map { item in
            if item.type == "image", let b64 = item.data, let mime = item.mimeType {
                return ["type": "image", "data": b64, "mimeType": mime]
            }
            return ["type": "text", "text": item.text ?? ""]
        }
        writeRPCResult(id: id, result: [
            "content": contentArray,
            "isError": bridgeResp.isError,
        ])

    default:
        if hasId {
            writeRPCError(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }
}
