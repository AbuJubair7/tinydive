import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

/// Reuses the existing TinyDictate.app and its already-downloaded TinyASR models
/// in ~/Library/Application Support/TinyDictate/models/ (no duplicate models, no extra RAM).
/// Reads finalized transcripts invisibly from TinyDictate.log so dictated words never need
/// to appear on screen.
final class VoiceBridge {
    struct TinyDictateShortcut: Codable {
        let kind: String
        let keyCode: Int64?
        let modifiers: Int
    }

    private let tinyDictateBundleId = "com.tinydictate.app"
    private let tinyDictateLogURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/TinyDictate.log")

    private(set) var isRecordingViaBridge = false
    private var activeSyntheticShortcut: TinyDictateShortcut?
    private var logStartOffset: UInt64 = 0
    private var pollWorkItem: DispatchWorkItem?
    private var logPollTimer: Timer?
    private var cancelWatchTimer: Timer?
    private var startGeneration: UInt64 = 0
    private var activeTranscriptHandler: ((String) -> Void)?
    var onUnexpectedCancel: (() -> Void)?

    var isTinyDictateInstalled: Bool {
        FileManager.default.fileExists(atPath: TinyDivePaths.tinyDictateAppURL.path)
    }

    var isTinyDictateRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: tinyDictateBundleId).isEmpty
    }

    var hasEnglishModel: Bool {
        FileManager.default.fileExists(atPath: TinyDivePaths.tinyDictateModelsURL.appendingPathComponent("en-ru-uk.tzf").path)
    }

    var hasBengaliModel: Bool {
        FileManager.default.fileExists(atPath: TinyDivePaths.tinyDictateModelsURL.appendingPathComponent("bn.tzf").path)
    }

    var currentShortcutLabel: String {
        guard let sc = readTinyDictateShortcut() else { return "Hold Left Control" }
        let modNames = modifierNames(from: sc.modifiers)
        switch sc.kind {
        case "singleModifier":
            let name = ShortcutSpec.modifierKeyName(sc.keyCode) ?? modNames.first ?? "Left Control"
            return "Hold \(name)"
        case "modifierCombo":
            return "Hold \(modNames.joined(separator: " + "))"
        case "key":
            let key = ShortcutSpec.keyCodeName(sc.keyCode)
            return "Hold \((modNames + [key]).joined(separator: " + "))"
        default:
            return "Hold Left Control"
        }
    }

    var isHoldingControlModifier: Bool {
        guard let sc = activeSyntheticShortcut else { return false }
        return (sc.modifiers & 1) != 0 && sc.kind != "key"
    }

    func currentLogEndOffset() -> UInt64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: tinyDictateLogURL.path),
              let size = attrs[.size] as? UInt64
        else { return 0 }
        return size
    }

    func ensureTinyDictateRunning(completion: @escaping (Bool) -> Void) {
        if isTinyDictateRunning {
            completion(true)
            return
        }
        guard isTinyDictateInstalled else {
            completion(false)
            return
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false
        NSWorkspace.shared.openApplication(at: TinyDivePaths.tinyDictateAppURL, configuration: cfg) { app, err in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                if let err {
                    Log.error("Failed to launch TinyDictate.app: \(err.localizedDescription)")
                    completion(false)
                } else {
                    Log.info("Launched TinyDictate.app pid=\(app?.processIdentifier ?? -1)")
                    completion(app != nil)
                }
            }
        }
    }

    /// Switches TinyDictate's active language using the existing downloaded models (en-ru-uk.tzf or bn.tzf).
    /// Preserves TinyDictate.app's code signature & macOS permissions because the app binary is untouched.
    func setLanguage(_ language: VoiceLanguage, completion: @escaping (Bool, String) -> Void) {
        let modelFile = (language == .english) ? "en-ru-uk.tzf" : "bn.tzf"
        let modelPath = TinyDivePaths.tinyDictateModelsURL.appendingPathComponent(modelFile).path
        guard FileManager.default.fileExists(atPath: modelPath) else {
            completion(false, "Missing \(modelFile) in TinyDictate models folder.")
            return
        }

        let currentDefaults = readDefaults()
        if (currentDefaults["activePackId"] as? String) == language.packId &&
           (currentDefaults["activeLangCode"] as? String) == language.rawValue
        {
            completion(true, "\(language.displayName) active")
            return
        }

        cancelDictation()

        let okPack = runDefaults(["write", tinyDictateBundleId, "activePackId", "-string", language.packId])
        let okLang = runDefaults(["write", tinyDictateBundleId, "activeLangCode", "-string", language.rawValue])
        guard okPack && okLang else {
            completion(false, "Could not update TinyDictate language.")
            return
        }

        Log.info("VoiceBridge switched language to \(language.displayName) (pack=\(language.packId))")

        let running = NSRunningApplication.runningApplications(withBundleIdentifier: tinyDictateBundleId)
        if running.isEmpty {
            completion(true, "Voice language: \(language.displayName)")
            return
        }
        for app in running { app.terminate() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.ensureTinyDictateRunning { ok in
                completion(ok, ok ? "Voice language: \(language.displayName)" : "Saved; reopen TinyDictate")
            }
        }
    }

    /// Starts invisible dictation via TinyDictate. Waits for any held summon key/modifier
    /// (e.g. Option + Space) to be released first so key auto-repeat never cancels TinyDictate.
    func startDictation(triggerKeyCode: CGKeyCode? = nil, onStarted: @escaping (Bool, String?) -> Void) {
        guard isTinyDictateInstalled else {
            onStarted(false, "TinyDictate.app not found in ~/Applications.")
            return
        }
        guard AXIsProcessTrusted() || CGPreflightPostEventAccess() else {
            onStarted(false, "Enable Accessibility for TinyDive to auto-listen.")
            return
        }

        startGeneration &+= 1
        let gen = startGeneration
        stopCancelWatch()

        ensureTinyDictateRunning { [weak self] ok in
            guard let self, self.startGeneration == gen else { return }
            guard ok else {
                onStarted(false, "Could not start TinyDictate.app.")
                return
            }

            self.waitForKeysReleased(triggerKeyCode: triggerKeyCode, maxWait: 1.0) { [weak self] in
                guard let self, self.startGeneration == gen else { return }
                self.logStartOffset = self.currentLogEndOffset()
                let sc = self.readTinyDictateShortcut() ?? TinyDictateShortcut(kind: "singleModifier", keyCode: 59, modifiers: 1)
                self.activeSyntheticShortcut = sc
                self.isRecordingViaBridge = true

                // Brief settle so focus lands on the hidden 1×1 catcher before TinyDictate reads AX focus.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    guard self.startGeneration == gen, self.isRecordingViaBridge else { return }
                    let posted = self.postShortcutDown(sc)
                    if posted {
                        Log.info("VoiceBridge START (logOffset=\(self.logStartOffset), kind=\(sc.kind), keyCode=\(String(describing: sc.keyCode)))")
                        self.startCancelWatch(sinceOffset: self.logStartOffset, gen: gen)
                        onStarted(true, nil)
                    } else {
                        self.isRecordingViaBridge = false
                        self.activeSyntheticShortcut = nil
                        onStarted(false, "Could not trigger TinyDictate.")
                    }
                }
            }
        }
    }

    private func waitForKeysReleased(triggerKeyCode: CGKeyCode?, maxWait: TimeInterval, completion: @escaping () -> Void) {
        let deadline = Date().addingTimeInterval(maxWait)
        func check() {
            let keyHeld: Bool = {
                guard let code = triggerKeyCode else { return false }
                return CGEventSource.keyState(.combinedSessionState, key: code)
            }()
            let flags = CGEventSource.flagsState(.combinedSessionState)
            let modHeld = flags.contains(.maskAlternate) || flags.contains(.maskCommand) || flags.contains(.maskShift) || flags.contains(.maskControl)
            if (!keyHeld && !modHeld) || Date() >= deadline {
                // Extra 90 ms settle so no trailing auto-repeat sneaks into TinyDictate after key release.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.09, execute: completion)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.03, execute: check)
            }
        }
        check()
    }

    private func startCancelWatch(sinceOffset offset: UInt64, gen: UInt64) {
        stopCancelWatch()
        cancelWatchTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] timer in
            guard let self, self.startGeneration == gen, self.isRecordingViaBridge else {
                timer.invalidate()
                return
            }
            if self.sawRecordingCancelled(sinceOffset: offset) {
                timer.invalidate()
                self.cancelWatchTimer = nil
                Log.info("VoiceBridge detected TinyDictate RECORDING CANCELLED while listening")
                // Release our synthetic hold cleanly so TinyDictate returns to idle.
                if let sc = self.activeSyntheticShortcut {
                    _ = self.postShortcutUp(sc)
                }
                self.isRecordingViaBridge = false
                self.activeSyntheticShortcut = nil
                self.onUnexpectedCancel?()
            }
        }
    }

    private func stopCancelWatch() {
        cancelWatchTimer?.invalidate()
        cancelWatchTimer = nil
    }

    private func sawRecordingCancelled(sinceOffset offset: UInt64) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: tinyDictateLogURL) else { return false }
        defer { try? fh.close() }
        let fileSize = (try? fh.seekToEnd()) ?? 0
        guard fileSize > offset else { return false }
        try? fh.seek(toOffset: offset)
        guard let data = try? fh.readToEnd(),
              let text = String(data: data, encoding: .utf8)
        else { return false }
        return text.contains("RECORDING CANCELLED")
    }

    /// Releases TinyDictate's hold trigger and waits up to 4.0s for the finalized beam=4 transcript in TinyDictate.log.
    func stopAndFetchTranscript(fallbackText: @escaping () -> String, completion: @escaping (String) -> Void) {
        stopCancelWatch()
        stopWatchingLog()
        guard isRecordingViaBridge, let sc = activeSyntheticShortcut else {
            completion("")
            return
        }
        let offset = logStartOffset
        _ = postShortcutUp(sc)
        Log.info("VoiceBridge STOP — awaiting TinyDictate transcript")
        isRecordingViaBridge = false
        activeSyntheticShortcut = nil

        activeTranscriptHandler = completion
        let deadline = Date().addingTimeInterval(4.0)
        logPollTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            if let transcript = self.readLatestTranscript(sinceOffset: offset) {
                timer.invalidate()
                self.logPollTimer = nil
                let handler = self.activeTranscriptHandler
                self.activeTranscriptHandler = nil
                Log.info("VoiceBridge captured transcript chars=\(transcript.count)")
                handler?(transcript)
                return
            }
            if Date() >= deadline {
                timer.invalidate()
                self.logPollTimer = nil
                let handler = self.activeTranscriptHandler
                self.activeTranscriptHandler = nil
                let fb = fallbackText().trimmingCharacters(in: .whitespacesAndNewlines)
                Log.info("VoiceBridge log wait timed out; fallback chars=\(fb.count)")
                handler?(fb)
            }
        }
    }

    func cancelDictation() {
        startGeneration &+= 1
        stopCancelWatch()
        stopWatchingLog()
        activeTranscriptHandler = nil
        if isRecordingViaBridge, let sc = activeSyntheticShortcut {
            _ = postShortcutUp(sc)
            Log.info("VoiceBridge CANCELLED")
        }
        isRecordingViaBridge = false
        activeSyntheticShortcut = nil
    }

    private func stopWatchingLog() {
        pollWorkItem?.cancel()
        pollWorkItem = nil
        logPollTimer?.invalidate()
        logPollTimer = nil
    }

    private func readLatestTranscript(sinceOffset offset: UInt64) -> String? {
        guard let fh = try? FileHandle(forReadingFrom: tinyDictateLogURL) else { return nil }
        defer { try? fh.close() }
        let fileSize = (try? fh.seekToEnd()) ?? 0
        guard fileSize > offset else { return nil }
        try? fh.seek(toOffset: offset)
        guard let data = try? fh.readToEnd(),
              let text = String(data: data, encoding: .utf8)
        else { return nil }

        // Parse lines matching: TRANSCRIPT RESULT: ... text="<transcript>"
        var found: String?
        for line in text.split(separator: "\n") {
            let s = String(line)
            guard s.contains("TRANSCRIPT RESULT:"), let range = s.range(of: "text=\"") else { continue }
            var tail = String(s[range.upperBound...])
            if tail.hasSuffix("\"") {
                tail.removeLast()
            }
            found = tail.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return found
    }

    // MARK: - Synthetic Shortcut Events (intentionally NOT tagged with TinyDictate's 0x5444_4943 so TinyDictate hears them)

    private func postShortcutDown(_ sc: TinyDictateShortcut) -> Bool {
        let source = CGEventSource(stateID: .hidSystemState)
        let flags = cgFlags(from: sc.modifiers)
        switch sc.kind {
        case "singleModifier":
            let code = CGKeyCode(sc.keyCode ?? 59)
            guard let ev = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true) else { return false }
            ev.type = .flagsChanged
            ev.flags = flags
            ev.setIntegerValueField(.eventSourceUserData, value: MacController.syntheticEventTag)
            ev.post(tap: .cghidEventTap)
            return true
        case "modifierCombo":
            guard let ev = CGEvent(keyboardEventSource: source, virtualKey: 59, keyDown: true) else { return false }
            ev.type = .flagsChanged
            ev.flags = flags
            ev.setIntegerValueField(.eventSourceUserData, value: MacController.syntheticEventTag)
            ev.post(tap: .cghidEventTap)
            return true
        case "key":
            let code = CGKeyCode(sc.keyCode ?? 49)
            guard let ev = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true) else { return false }
            ev.flags = flags
            ev.setIntegerValueField(.eventSourceUserData, value: MacController.syntheticEventTag)
            ev.post(tap: .cghidEventTap)
            return true
        default:
            return false
        }
    }

    private func postShortcutUp(_ sc: TinyDictateShortcut) -> Bool {
        let source = CGEventSource(stateID: .hidSystemState)
        switch sc.kind {
        case "singleModifier":
            let code = CGKeyCode(sc.keyCode ?? 59)
            guard let ev = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { return false }
            ev.type = .flagsChanged
            ev.flags = []
            ev.setIntegerValueField(.eventSourceUserData, value: MacController.syntheticEventTag)
            ev.post(tap: .cghidEventTap)
            return true
        case "modifierCombo":
            guard let ev = CGEvent(keyboardEventSource: source, virtualKey: 59, keyDown: false) else { return false }
            ev.type = .flagsChanged
            ev.flags = []
            ev.setIntegerValueField(.eventSourceUserData, value: MacController.syntheticEventTag)
            ev.post(tap: .cghidEventTap)
            return true
        case "key":
            let code = CGKeyCode(sc.keyCode ?? 49)
            guard let ev = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { return false }
            ev.flags = cgFlags(from: sc.modifiers)
            ev.setIntegerValueField(.eventSourceUserData, value: MacController.syntheticEventTag)
            ev.post(tap: .cghidEventTap)
            return true
        default:
            return false
        }
    }

    private func readDefaults() -> [String: Any] {
        UserDefaults(suiteName: tinyDictateBundleId)?.dictionaryRepresentation() ?? [:]
    }

    private func readTinyDictateShortcut() -> TinyDictateShortcut? {
        if let data = UserDefaults(suiteName: tinyDictateBundleId)?.data(forKey: "shortcutSpec"),
           let sc = try? JSONDecoder().decode(TinyDictateShortcut.self, from: data)
        {
            return sc
        }
        if UserDefaults(suiteName: tinyDictateBundleId)?.string(forKey: "shortcutOption") == "controlOption" {
            return TinyDictateShortcut(kind: "modifierCombo", keyCode: nil, modifiers: 3)
        }
        return nil
    }

    private func cgFlags(from mask: Int) -> CGEventFlags {
        var flags: CGEventFlags = []
        if (mask & (1 << 0)) != 0 { flags.insert(.maskControl) }
        if (mask & (1 << 1)) != 0 { flags.insert(.maskAlternate) }
        if (mask & (1 << 2)) != 0 { flags.insert(.maskShift) }
        if (mask & (1 << 3)) != 0 { flags.insert(.maskCommand) }
        if (mask & (1 << 4)) != 0 { flags.insert(.maskSecondaryFn) }
        return flags
    }

    private func modifierNames(from mask: Int) -> [String] {
        var parts: [String] = []
        if (mask & 1) != 0 { parts.append("Control") }
        if (mask & 2) != 0 { parts.append("Option") }
        if (mask & 4) != 0 { parts.append("Shift") }
        if (mask & 8) != 0 { parts.append("Command") }
        if (mask & 16) != 0 { parts.append("Fn") }
        return parts
    }

    private func runDefaults(_ args: [String]) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        proc.arguments = args
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }
}
