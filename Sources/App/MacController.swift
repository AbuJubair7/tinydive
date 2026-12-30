import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

final class MacController {
    /// Synthetic event tag so TinyDive's own event tap ignores its injected key/mouse events.
    static let syntheticEventTag: Int64 = 0x5444_4956 // "TDIV"

    /// Tracks the last active external application (so if TinyDive itself is focused, accessibility_tree still inspects the user's app).
    private var lastExternalAppPID: pid_t?
    private let ownBundleId = Bundle.main.bundleIdentifier ?? "com.tinydive.app"
    private let safety = SafetyGuard.shared

    init() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier != self.ownBundleId
            else { return }
            self.lastExternalAppPID = app.processIdentifier
        }
        if let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier != ownBundleId {
            lastExternalAppPID = front.processIdentifier
        }
    }

    // MARK: - Dispatch

    func handle(
        request: BridgeRequest,
        onShowResponse: @escaping (String, Bool) -> Void,
        onShowStatus: @escaping (AssistantStatusKind, String) -> Void
    ) -> BridgeResponse {
        switch request.tool {
        case "show_response":
            guard let text = request.arguments["text"]?.stringValue else {
                return .error("Missing required 'text' argument.")
            }
            let append = request.arguments["append"]?.boolValue ?? false
            Log.action("show_response", detail: "append=\(append) chars=\(text.count) text=\"\(preview(text))\"")
            DispatchQueue.main.async {
                onShowResponse(text, append)
            }
            return .text("Response displayed in floating window.")

        case "show_status":
            let rawState = request.arguments["state"]?.stringValue ?? "acting"
            let message = request.arguments["message"]?.stringValue ?? ""
            let state = AssistantStatusKind(rawValue: rawState) ?? .acting
            Log.action("show_status", detail: "state=\(state.rawValue) message=\"\(preview(message))\"")
            DispatchQueue.main.async {
                onShowStatus(state, message)
            }
            return .text("Status updated: \(state.rawValue) — \(message)")

        case "screenshot":
            if let blocked = safety.checkAllowedControlAction() { return .error(blocked) }
            let windowTitle = request.arguments["window_title"]?.stringValue
            let appName = request.arguments["app_name"]?.stringValue
            let showGrid = request.arguments["grid"]?.boolValue ?? false
            return captureScreenshot(windowTitle: windowTitle, appName: appName, showGrid: showGrid)

        case "accessibility_tree":
            if let blocked = safety.checkAllowedControlAction() { return .error(blocked) }
            let maxDepth = min(12, max(1, request.arguments["max_depth"]?.intValue ?? 6))
            let maxElements = min(400, max(10, request.arguments["max_elements"]?.intValue ?? 180))
            return readAccessibilityTree(maxDepth: maxDepth, maxElements: maxElements)

        case "click":
            if let blocked = safety.checkAllowedControlAction() { return .error(blocked) }
            guard let x = request.arguments["x"]?.doubleValue,
                  let y = request.arguments["y"]?.doubleValue
            else { return .error("Missing numeric x/y arguments.") }
            return performClick(x: x, y: y, kind: .leftSingle)

        case "double_click":
            if let blocked = safety.checkAllowedControlAction() { return .error(blocked) }
            guard let x = request.arguments["x"]?.doubleValue,
                  let y = request.arguments["y"]?.doubleValue
            else { return .error("Missing numeric x/y arguments.") }
            return performClick(x: x, y: y, kind: .leftDouble)

        case "right_click":
            if let blocked = safety.checkAllowedControlAction() { return .error(blocked) }
            guard let x = request.arguments["x"]?.doubleValue,
                  let y = request.arguments["y"]?.doubleValue
            else { return .error("Missing numeric x/y arguments.") }
            return performClick(x: x, y: y, kind: .rightSingle)

        case "type_text":
            if let blocked = safety.checkAllowedControlAction() { return .error(blocked) }
            guard let text = request.arguments["text"]?.stringValue else {
                return .error("Missing 'text' argument.")
            }
            return typeText(text)

        case "press_key":
            if let blocked = safety.checkAllowedControlAction() { return .error(blocked) }
            guard let key = request.arguments["key"]?.stringValue else {
                return .error("Missing 'key' argument.")
            }
            return pressKey(key)

        case "scroll":
            if let blocked = safety.checkAllowedControlAction() { return .error(blocked) }
            let dir = (request.arguments["direction"]?.stringValue ?? "down").lowercased()
            let amount = min(50, max(1, request.arguments["amount"]?.intValue ?? 5))
            let x = request.arguments["x"]?.doubleValue
            let y = request.arguments["y"]?.doubleValue
            return performScroll(direction: dir, amount: amount, x: x, y: y)

        case "open_app":
            if let blocked = safety.checkAllowedControlAction() { return .error(blocked) }
            guard let name = request.arguments["name"]?.stringValue, !name.isEmpty else {
                return .error("Missing 'name' argument.")
            }
            return openApp(name: name)

        case "run_applescript":
            if let blocked = safety.checkAllowedControlAction() { return .error(blocked) }
            guard let script = request.arguments["script"]?.stringValue, !script.isEmpty else {
                return .error("Missing 'script' argument.")
            }
            if let refusal = safety.checkAppleScript(script) {
                return .error(refusal)
            }
            return runAppleScript(script)

        case "clipboard_read":
            if let blocked = safety.checkAllowedControlAction() { return .error(blocked) }
            let text = DispatchQueue.main.sync { NSPasteboard.general.string(forType: .string) ?? "" }
            Log.action("clipboard_read", detail: "chars=\(text.count)")
            return .text(text)

        case "clipboard_write":
            if let blocked = safety.checkAllowedControlAction() { return .error(blocked) }
            guard let text = request.arguments["text"]?.stringValue else {
                return .error("Missing 'text' argument.")
            }
            DispatchQueue.main.sync {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            Log.action("clipboard_write", detail: "chars=\(text.count) text=\"\(preview(text))\"")
            return .text("Copied \(text.count) characters to clipboard.")

        case "wait":
            if let blocked = safety.checkAllowedControlAction() { return .error(blocked) }
            let ms = min(30_000, max(0, request.arguments["milliseconds"]?.intValue ?? 500))
            Log.action("wait", detail: "ms=\(ms)")
            let deadline = Date().addingTimeInterval(Double(ms) / 1000.0)
            while Date() < deadline {
                if safety.isKilled {
                    return .error("WAIT INTERRUPTED: Kill switch activated.")
                }
                Thread.sleep(forTimeInterval: min(0.05, max(0.005, deadline.timeIntervalSinceNow)))
            }
            return .text("Waited \(ms) ms.")

        default:
            return .error("Unknown tool: \(request.tool)")
        }
    }

    // MARK: - Screenshot

    private func captureScreenshot(windowTitle: String?, appName: String?, showGrid: Bool) -> BridgeResponse {
        guard CGPreflightScreenCaptureAccess() else {
            Log.safety("screenshot denied: Screen Recording permission not granted")
            return .error("Screen Recording permission is not enabled for TinyDive. Enable it in System Settings → Privacy & Security → Screen Recording.")
        }

        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinydive-shot-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        var args = ["-x", "-t", "png"]
        var capturedLabel = "full screen"
        var targetBounds: CGRect?

        if windowTitle != nil || appName != nil {
            if let match = findWindow(titleSubstring: windowTitle, appName: appName) {
                args.append(contentsOf: ["-o", "-l", "\(match.windowId)"])
                capturedLabel = "window '\(match.ownerName) — \(match.title)'"
                targetBounds = match.bounds
            } else {
                Log.action("screenshot", detail: "window not found (app=\(appName ?? ""), title=\(windowTitle ?? "")), falling back to full screen")
            }
        }
        args.append(tmpURL.path)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        proc.arguments = args
        let errPipe = Pipe()
        proc.standardError = errPipe
        safety.registerActionProcess(proc)
        defer { safety.registerActionProcess(nil) }

        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            Log.error("screencapture launch failed: \(error.localizedDescription)")
            return .error("Failed to launch screencapture: \(error.localizedDescription)")
        }

        if safety.isKilled {
            return .error("Screenshot aborted by kill switch.")
        }

        guard proc.terminationStatus == 0,
              let src = CGImageSourceCreateWithURL(tmpURL as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil)
        else {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            Log.error("screencapture failed rc=\(proc.terminationStatus) err=\(errText)")
            return .error("Screenshot failed (rc=\(proc.terminationStatus)). \(errText.trimmingCharacters(in: .whitespacesAndNewlines))")
        }

        let maxWidth = 1280
        let baseScaled = downscale(cgImage, maxWidth: maxWidth) ?? cgImage
        let scaled = showGrid ? (drawCoordinateGrid(on: baseScaled) ?? baseScaled) : baseScaled
        guard let jpegData = encodeJPEG(scaled, quality: 0.78) else {
            return .error("Failed to encode screenshot as JPEG.")
        }

        let screenRect = targetBounds ?? CGDisplayBounds(CGMainDisplayID())
        let b64 = jpegData.base64EncodedString()
        Log.action("screenshot", detail: "target=\(capturedLabel) grid=\(showGrid) raw=\(cgImage.width)x\(cgImage.height) scaled=\(scaled.width)x\(scaled.height) bytes=\(jpegData.count)")

        let meta = "Captured \(capturedLabel)\(showGrid ? " (with 100 px grid)" : ""). Image size: \(scaled.width)x\(scaled.height) px. Logical coordinate space: x=[\(Int(screenRect.minX))..\(Int(screenRect.maxX))], y=[\(Int(screenRect.minY))..\(Int(screenRect.maxY))] (use logical points for click/scroll)."
        return .success([
            .text(meta),
            .image(base64: b64, mimeType: "image/jpeg"),
        ])
    }

    private struct WindowMatch {
        let windowId: CGWindowID
        let ownerName: String
        let title: String
        let bounds: CGRect
    }

    private func findWindow(titleSubstring: String?, appName: String?) -> WindowMatch? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        let titleNeedle = titleSubstring?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let appNeedle = appName?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)

        for info in list {
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            if layer != 0 { continue }
            let owner = (info[kCGWindowOwnerName as String] as? String) ?? ""
            if owner == "TinyDive" { continue }
            let title = (info[kCGWindowName as String] as? String) ?? ""
            guard let wid = info[kCGWindowNumber as String] as? CGWindowID else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  bounds.width >= 60, bounds.height >= 40
            else { continue }

            let ownerMatch = (appNeedle == nil || appNeedle!.isEmpty || owner.lowercased().contains(appNeedle!))
            let titleMatch = (titleNeedle == nil || titleNeedle!.isEmpty || title.lowercased().contains(titleNeedle!))
            if ownerMatch && titleMatch {
                return WindowMatch(windowId: wid, ownerName: owner, title: title, bounds: bounds)
            }
        }
        return nil
    }

    private func downscale(_ image: CGImage, maxWidth: Int) -> CGImage? {
        if image.width <= maxWidth { return image }
        let ratio = Double(maxWidth) / Double(image.width)
        let newW = maxWidth
        let newH = max(1, Int((Double(image.height) * ratio).rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: newW,
                  height: newH,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: newW, height: newH))
        return ctx.makeImage()
    }

    /// Borrowed from Saydo (MIT, copyright Shahan): draws a faint numbered 100 px coordinate grid
    /// onto the downscaled screenshot so models can read coordinates instead of guessing.
    private func drawCoordinateGrid(on image: CGImage) -> CGImage? {
        let w = image.width
        let h = image.height
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: w,
                  height: h,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        let lineColor = CGColor(srgbRed: 1.0, green: 0.1, blue: 0.78, alpha: 0.28)
        ctx.setStrokeColor(lineColor)
        ctx.setLineWidth(1.0)
        for x in stride(from: 100, to: w, by: 100) {
            ctx.move(to: CGPoint(x: CGFloat(x) + 0.5, y: 0))
            ctx.addLine(to: CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(h)))
        }
        for y in stride(from: 100, to: h, by: 100) {
            let cy = CGFloat(h - y) + 0.5
            ctx.move(to: CGPoint(x: 0, y: cy))
            ctx.addLine(to: CGPoint(x: CGFloat(w), y: cy))
        }
        ctx.strokePath()

        // Draw crisp top-left numeric labels using NSGraphicsContext so coordinates are readable.
        NSGraphicsContext.saveGraphicsState()
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.current = nsCtx
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold),
            .foregroundColor: NSColor(calibratedRed: 1.0, green: 0.1, blue: 0.78, alpha: 0.92),
        ]
        for x in stride(from: 100, to: w, by: 100) {
            ("\(x)" as NSString).draw(at: NSPoint(x: CGFloat(x) + 2, y: CGFloat(h - 14)), withAttributes: attrs)
        }
        for y in stride(from: 100, to: h, by: 100) {
            ("\(y)" as NSString).draw(at: NSPoint(x: 3, y: CGFloat(h - y) - 13), withAttributes: attrs)
        }
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }

    private func encodeJPEG(_ image: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, image, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    // MARK: - Accessibility Tree

    private func readAccessibilityTree(maxDepth: Int, maxElements: Int) -> BridgeResponse {
        guard AXIsProcessTrusted() else {
            Log.safety("accessibility_tree denied: AX permission not granted")
            return .error("Accessibility permission is not enabled for TinyDive. Enable it in System Settings → Privacy & Security → Accessibility.")
        }

        let targetApp = targetExternalApp()
        guard let app = targetApp else {
            return .error("No frontmost external application found.")
        }
        let appName = app.localizedName ?? "Unknown"
        let appEl = AXUIElementCreateApplication(app.processIdentifier)

        var lines: [String] = []
        lines.append("App: \(appName) (pid=\(app.processIdentifier))")

        // Collect focused window first if available, else all app windows.
        var rootElements: [AXUIElement] = []
        if let focusedWin = axElement(appEl, kAXFocusedWindowAttribute) {
            rootElements.append(focusedWin)
        } else if let windows = axElements(appEl, kAXWindowsAttribute), !windows.isEmpty {
            rootElements.append(contentsOf: windows.prefix(2))
        } else {
            rootElements.append(appEl)
        }

        var count = 0
        func walk(_ el: AXUIElement, depth: Int) {
            guard count < maxElements, depth <= maxDepth, !safety.isKilled else { return }
            let role = axString(el, kAXRoleAttribute) ?? ""
            let subrole = axString(el, kAXSubroleAttribute)
            let title = axString(el, kAXTitleAttribute)
            let desc = axString(el, kAXDescriptionAttribute)
            let placeholder = axString(el, kAXPlaceholderValueAttribute)
            let val = (subrole == "AXSecureTextField") ? "<REDACTED PASSWORD>" : axValueString(el)
            let focused = axBool(el, kAXFocusedAttribute) ?? false
            let enabled = axBool(el, kAXEnabledAttribute) ?? true
            let frame = axFrame(el)

            let hasUsefulText = (title != nil && !title!.isEmpty) ||
                (desc != nil && !desc!.isEmpty) ||
                (placeholder != nil && !placeholder!.isEmpty) ||
                (val != nil && !val!.isEmpty)
            let isActionableRole = [
                "AXWindow", "AXButton", "AXTextField", "AXTextArea", "AXStaticText",
                "AXLink", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXComboBox",
                "AXMenuButton", "AXMenuItem", "AXTab", "AXHeading", "AXRow", "AXCell",
                "AXWebArea", "AXToolbar", "AXSearchField",
            ].contains(role)

            if hasUsefulText || isActionableRole || focused {
                let indent = String(repeating: "  ", count: depth)
                var parts: [String] = [role.isEmpty ? "AXElement" : role]
                if let subrole, !subrole.isEmpty, subrole != role { parts.append("[\(subrole)]") }
                if let t = title, !t.isEmpty { parts.append("title=\"\(trim(t, 70))\"") }
                if let d = desc, !d.isEmpty, d != title { parts.append("desc=\"\(trim(d, 70))\"") }
                if let p = placeholder, !p.isEmpty { parts.append("placeholder=\"\(trim(p, 50))\"") }
                if let v = val, !v.isEmpty, v != title { parts.append("value=\"\(trim(v, 90))\"") }
                if let f = frame, f.width > 0, f.height > 0 {
                    let cx = Int((f.midX).rounded())
                    let cy = Int((f.midY).rounded())
                    parts.append("pos=(\(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height))) center=(\(cx),\(cy))")
                }
                if focused { parts.append("FOCUSED") }
                if !enabled { parts.append("DISABLED") }
                lines.append("\(indent)\(parts.joined(separator: " "))")
                count += 1
            }

            if let children = axElements(el, kAXChildrenAttribute) {
                for child in children {
                    if count >= maxElements || safety.isKilled { break }
                    walk(child, depth: depth + 1)
                }
            }
        }

        for root in rootElements {
            walk(root, depth: 0)
        }
        if count >= maxElements {
            lines.append("... (truncated at \(maxElements) elements)")
        }

        Log.action("accessibility_tree", detail: "app=\"\(appName)\" elements=\(count)")
        return .text(lines.joined(separator: "\n"))
    }

    private func targetExternalApp() -> NSRunningApplication? {
        if let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier != ownBundleId {
            lastExternalAppPID = front.processIdentifier
            return front
        }
        if let pid = lastExternalAppPID, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated {
            return app
        }
        return NSWorkspace.shared.runningApplications.first {
            $0.activationPolicy == .regular && $0.bundleIdentifier != ownBundleId && !$0.isHidden
        }
    }

    // MARK: - Mouse / Keyboard

    private enum ClickKind {
        case leftSingle
        case leftDouble
        case rightSingle

        var name: String {
            switch self {
            case .leftSingle: return "click"
            case .leftDouble: return "double_click"
            case .rightSingle: return "right_click"
            }
        }
    }

    private func performClick(x: Double, y: Double, kind: ClickKind) -> BridgeResponse {
        guard AXIsProcessTrusted() || CGPreflightPostEventAccess() else {
            return .error("Accessibility permission is required to click. Enable TinyDive in System Settings → Privacy & Security → Accessibility.")
        }
        if let paused = checkMouseTakeoverNow() { return .error(paused) }
        let point = CGPoint(x: x, y: y)
        let source = CGEventSource(stateID: .hidSystemState)

        // Move mouse smoothly first so hover menus/web controls react properly.
        if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
            move.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
            move.post(tap: .cghidEventTap)
        }
        Thread.sleep(forTimeInterval: 0.03)

        switch kind {
        case .leftSingle:
            postMouse(source: source, type: .leftMouseDown, point: point, button: .left, clickState: 1)
            Thread.sleep(forTimeInterval: 0.025)
            postMouse(source: source, type: .leftMouseUp, point: point, button: .left, clickState: 1)
        case .leftDouble:
            for i in 1...2 {
                postMouse(source: source, type: .leftMouseDown, point: point, button: .left, clickState: Int64(i))
                Thread.sleep(forTimeInterval: 0.02)
                postMouse(source: source, type: .leftMouseUp, point: point, button: .left, clickState: Int64(i))
                Thread.sleep(forTimeInterval: 0.04)
            }
        case .rightSingle:
            postMouse(source: source, type: .rightMouseDown, point: point, button: .right, clickState: 1)
            Thread.sleep(forTimeInterval: 0.025)
            postMouse(source: source, type: .rightMouseUp, point: point, button: .right, clickState: 1)
        }

        if let cur = CGEvent(source: nil)?.location {
            safety.recordSyntheticCursor(cur)
        } else {
            safety.recordSyntheticCursor(point)
        }
        Log.action(kind.name, detail: "x=\(Int(x.rounded())) y=\(Int(y.rounded()))")
        return .text("\(kind.name) at (\(Int(x.rounded())), \(Int(y.rounded()))).")
    }

    private func checkMouseTakeoverNow() -> String? {
        guard let loc = CGEvent(source: nil)?.location else { return nil }
        return safety.checkMouseTakeover(currentLocation: loc)
    }

    private func postMouse(source: CGEventSource?, type: CGEventType, point: CGPoint, button: CGMouseButton, clickState: Int64) {
        guard let ev = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { return }
        ev.setIntegerValueField(.mouseEventClickState, value: clickState)
        ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
        ev.post(tap: .cghidEventTap)
    }

    private func typeText(_ text: String) -> BridgeResponse {
        guard AXIsProcessTrusted() || CGPreflightPostEventAccess() else {
            return .error("Accessibility permission is required to type text. Enable TinyDive in System Settings → Privacy & Security → Accessibility.")
        }

        if let paused = checkMouseTakeoverNow() { return .error(paused) }
        // Non-negotiable safety check: never type into password fields!
        if isFocusedElementSecurePasswordField() {
            Log.safety("Blocked type_text into AXSecureTextField")
            return .error("SAFETY BLOCK: Refused to type into a password field. Stop and ask the user to type it themselves.")
        }

        let source = CGEventSource(stateID: .privateState)
        for scalar in text.unicodeScalars {
            if safety.isKilled {
                Log.killSwitch("type_text halted mid-string")
                return .error("TYPE INTERRUPTED: Kill switch activated.")
            }
            if scalar == "\n" || scalar == "\r" {
                if let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Return), keyDown: true),
                   let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Return), keyDown: false)
                {
                    down.flags = []
                    up.flags = []
                    down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
                    up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
                    down.post(tap: .cghidEventTap)
                    up.post(tap: .cghidEventTap)
                }
            } else {
                var units = Array(String(scalar).utf16)
                guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                      let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
                else { continue }
                down.flags = []
                up.flags = []
                down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
                up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
                units.withUnsafeMutableBufferPointer { buf in
                    if let base = buf.baseAddress {
                        down.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: base)
                        up.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: base)
                    }
                }
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
            usleep(1200)
        }

        Log.action("type_text", detail: "chars=\(text.count) text=\"\(preview(text))\"")
        return .text("Typed \(text.count) characters.")
    }

    private func pressKey(_ spec: String) -> BridgeResponse {
        guard AXIsProcessTrusted() || CGPreflightPostEventAccess() else {
            return .error("Accessibility permission is required to press keys. Enable TinyDive in System Settings → Privacy & Security → Accessibility.")
        }
        if let paused = checkMouseTakeoverNow() { return .error(paused) }

        let tokens = spec.split(separator: "+").map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        guard !tokens.isEmpty else {
            return .error("Empty key specification.")
        }

        var flags: CGEventFlags = []
        var keyToken: String?
        for tok in tokens {
            switch tok {
            case "command", "cmd", "⌘", "meta", "super": flags.insert(.maskCommand)
            case "shift", "⇧": flags.insert(.maskShift)
            case "option", "opt", "alt", "⌥": flags.insert(.maskAlternate)
            case "control", "ctrl", "⌃": flags.insert(.maskControl)
            case "fn": flags.insert(.maskSecondaryFn)
            default: keyToken = tok
            }
        }

        guard let kt = keyToken, let code = keyCode(for: kt) else {
            return .error("Unrecognized key name in '\(spec)'. Try e.g. 'Return', 'Escape', 'Command + S', 'a'.")
        }

        let source = CGEventSource(stateID: .privateState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)
        else {
            return .error("Failed to create key event.")
        }
        down.flags = flags
        up.flags = flags
        down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
        up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
        down.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.025)
        up.post(tap: .cghidEventTap)

        Log.action("press_key", detail: "key=\"\(spec)\"")
        return .text("Pressed \(spec).")
    }

    private func performScroll(direction: String, amount: Int, x: Double?, y: Double?) -> BridgeResponse {
        guard AXIsProcessTrusted() || CGPreflightPostEventAccess() else {
            return .error("Accessibility permission is required to scroll. Enable TinyDive in System Settings → Privacy & Security → Accessibility.")
        }
        if let paused = checkMouseTakeoverNow() { return .error(paused) }
        let source = CGEventSource(stateID: .hidSystemState)
        if let x, let y,
           let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: x, y: y), mouseButton: .left)
        {
            move.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
            move.post(tap: .cghidEventTap)
            Thread.sleep(forTimeInterval: 0.02)
            safety.recordSyntheticCursor(CGPoint(x: x, y: y))
        }
        let delta: Int32 = (direction == "up") ? Int32(amount) : Int32(-amount)
        guard let scrollEv = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0) else {
            return .error("Failed to create scroll event.")
        }
        scrollEv.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
        scrollEv.post(tap: .cghidEventTap)
        Log.action("scroll", detail: "dir=\(direction) amount=\(amount) pos=\(x.map { "\(Int($0))" } ?? "-"),\(y.map { "\(Int($0))" } ?? "-")")
        return .text("Scrolled \(direction) by \(amount) lines.")
    }

    // MARK: - Open App & AppleScript

    private func openApp(name: String) -> BridgeResponse {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-a", name]
        let errPipe = Pipe()
        proc.standardError = errPipe
        safety.registerActionProcess(proc)
        defer { safety.registerActionProcess(nil) }

        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return .error("Failed to open app '\(name)': \(error.localizedDescription)")
        }

        if proc.terminationStatus != 0 {
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return .error("Could not open '\(name)': \(err.trimmingCharacters(in: .whitespacesAndNewlines))")
        }

        Thread.sleep(forTimeInterval: 0.35)
        Log.action("open_app", detail: "name=\"\(name)\"")
        return .text("Opened \(name).")
    }

    private func runAppleScript(_ script: String) -> BridgeResponse {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        safety.registerActionProcess(proc)
        defer { safety.registerActionProcess(nil) }

        do {
            try proc.run()
        } catch {
            Log.error("osascript launch failed: \(error.localizedDescription)")
            return .error("Failed to run AppleScript: \(error.localizedDescription)")
        }

        let deadline = Date().addingTimeInterval(20.0)
        while proc.isRunning && Date() < deadline {
            if safety.isKilled {
                proc.terminate()
                Log.killSwitch("osascript terminated by kill switch")
                return .error("APPLESCRIPT INTERRUPTED: Kill switch activated.")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning {
            proc.terminate()
            Log.error("osascript timed out")
            return .error("AppleScript timed out after 20 seconds.")
        }

        let outStr = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let errStr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        Log.action("run_applescript", detail: "rc=\(proc.terminationStatus) script=\"\(preview(script, 140))\" out=\"\(preview(outStr, 120))\"")

        if proc.terminationStatus != 0 {
            return .error("AppleScript error (\(proc.terminationStatus)): \(errStr)")
        }
        return .text(outStr.isEmpty ? "OK" : outStr)
    }

    // MARK: - Helpers

    private func isFocusedElementSecurePasswordField() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let sys = AXUIElementCreateSystemWide()
        if let el = axElement(sys, kAXFocusedUIElementAttribute) {
            if axString(el, kAXSubroleAttribute) == "AXSecureTextField" {
                return true
            }
        }
        if let app = NSWorkspace.shared.frontmostApplication {
            let appEl = AXUIElementCreateApplication(app.processIdentifier)
            if let el = axElement(appEl, kAXFocusedUIElementAttribute) {
                if axString(el, kAXSubroleAttribute) == "AXSecureTextField" {
                    return true
                }
            }
        }
        return false
    }

    private func axElement(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXUIElementGetTypeID()
        else { return nil }
        return (ref as! AXUIElement)
    }

    private func axElements(_ el: AXUIElement, _ attr: String) -> [AXUIElement]? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success,
              let arr = ref as? [AXUIElement]
        else { return nil }
        return arr
    }

    private func axString(_ el: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    private func axValueString(_ el: AXUIElement) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &ref) == .success, let ref else {
            return nil
        }
        if let s = ref as? String { return s }
        if let n = ref as? NSNumber { return n.stringValue }
        return nil
    }

    private func axBool(_ el: AXUIElement, _ attr: String) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success,
              let n = ref as? NSNumber
        else { return nil }
        return n.boolValue
    }

    private func axFrame(_ el: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID()
        else { return nil }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &sz)
        else { return nil }
        return CGRect(origin: pt, size: sz)
    }

    private func keyCode(for token: String) -> CGKeyCode? {
        let map: [String: Int] = [
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D,
            "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H,
            "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
            "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P,
            "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
            "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
            "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
            "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
            "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7,
            "8": kVK_ANSI_8, "9": kVK_ANSI_9,
            "return": kVK_Return, "enter": kVK_Return,
            "escape": kVK_Escape, "esc": kVK_Escape,
            "tab": kVK_Tab,
            "space": kVK_Space,
            "delete": kVK_Delete, "backspace": kVK_Delete,
            "forwarddelete": kVK_ForwardDelete,
            "left": kVK_LeftArrow, "leftarrow": kVK_LeftArrow,
            "right": kVK_RightArrow, "rightarrow": kVK_RightArrow,
            "up": kVK_UpArrow, "uparrow": kVK_UpArrow,
            "down": kVK_DownArrow, "downarrow": kVK_DownArrow,
            "home": kVK_Home, "end": kVK_End,
            "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
            "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4,
            "f5": kVK_F5, "f6": kVK_F6, "f7": kVK_F7, "f8": kVK_F8,
            "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
            "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket,
            "]": kVK_ANSI_RightBracket, "\\": kVK_ANSI_Backslash, ";": kVK_ANSI_Semicolon,
            "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period,
            "/": kVK_ANSI_Slash, "`": kVK_ANSI_Grave,
        ]
        return map[token].map { CGKeyCode($0) }
    }

    private func trim(_ s: String, _ maxLen: Int) -> String {
        let single = s.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        if single.count <= maxLen { return single }
        return String(single.prefix(maxLen)) + "…"
    }

    private func preview(_ s: String, _ maxLen: Int = 100) -> String {
        trim(s, maxLen)
    }
}
