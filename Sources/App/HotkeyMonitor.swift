import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

/// Handles:
/// 1. Global summon/dismiss shortcut (Carbon RegisterEventHotKey works even without AX permission,
///    default Option + Space; customizable via Shortcut Recorder).
/// 2. Global double-Escape kill switch (CGEventTap when AX/Input Monitoring is granted,
///    plus NSEvent global/local monitors fallback). Matches munim-computer-use's Esc×2 stop.
/// 3. Shortcut capture mode for the Settings recorder.
final class HotkeyMonitor {
    var summonShortcut: ShortcutSpec = .optionSpace {
        didSet {
            guard isRunning else { return }
            registerCarbonHotkey()
        }
    }

    var onSummonToggle: (() -> Void)?
    var onTripleEscapeKill: (() -> Void)?
    var onTrustChanged: ((Bool) -> Void)?

    // Capture mode for Settings shortcut recorder.
    var isCapturing = false {
        didSet {
            resetCaptureState()
            if isCapturing {
                unregisterCarbonHotkey()
            } else if isRunning {
                registerCarbonHotkey()
            }
        }
    }
    var onCapturePreview: ((ShortcutSpec?) -> Void)?
    var onCaptureComplete: ((ShortcutSpec) -> Void)?
    var onCaptureEscape: (() -> Void)?

    private var isRunning = false
    private var hotKeyRef: EventHotKeyRef?
    private var carbonEventHandler: EventHandlerRef?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var globalEscMonitor: Any?
    private var localKeyMonitor: Any?
    private var trustPollTimer: Timer?

    private(set) var isTrusted: Bool = AXIsProcessTrusted()
    private(set) var hasScreenRecording: Bool = CGPreflightScreenCaptureAccess()

    // Double-Escape kill switch tracking (matches munim-computer-use).
    private var escapeTimestamps: [TimeInterval] = []
    private var lastEscapeTimestamp: TimeInterval = 0
    private let doubleEscapeWindow: TimeInterval = 1.0
    private let escapeDedupWindow: TimeInterval = 0.05

    // Capture tracking.
    private var captureMods: ShortcutModifiers = []
    private var captureKeyCode: Int64?

    deinit {
        stop()
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    static func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    static func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    static func openInputMonitoringSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    static func promptAccessibility() -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func promptScreenRecording() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        installCarbonHandler()
        registerCarbonHotkey()
        installEventTapIfPossible()
        installFallbackMonitors()
        startTrustPolling()
        Log.info("HotkeyMonitor started: summon='\(summonShortcut.displayName)' axTrusted=\(isTrusted) listenEvent=\(CGPreflightListenEventAccess()) postEvent=\(CGPreflightPostEventAccess()) screenRec=\(hasScreenRecording)")
    }

    func stop() {
        isRunning = false
        trustPollTimer?.invalidate()
        trustPollTimer = nil
        unregisterCarbonHotkey()
        if let handler = carbonEventHandler {
            RemoveEventHandler(handler)
            carbonEventHandler = nil
        }
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
        if let mon = globalEscMonitor {
            NSEvent.removeMonitor(mon)
            globalEscMonitor = nil
        }
        if let mon = localKeyMonitor {
            NSEvent.removeMonitor(mon)
            localKeyMonitor = nil
        }
    }

    func refreshPermissions() {
        let trusted = AXIsProcessTrusted()
        let screen = CGPreflightScreenCaptureAccess()
        let changed = (trusted != isTrusted) || (screen != hasScreenRecording)
        isTrusted = trusted
        hasScreenRecording = screen
        if eventTap == nil && trusted {
            installEventTapIfPossible()
        }
        if changed {
            Log.info("Permissions updated: axTrusted=\(trusted) screenRec=\(screen)")
            onTrustChanged?(trusted)
        }
    }

    // MARK: - Carbon Global Hotkey (works with or without AX permission)

    private func installCarbonHandler() {
        guard carbonEventHandler == nil else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let callback: EventHandlerUPP = { _, event, userData in
            guard let userData, let event else { return OSStatus(eventNotHandledErr) }
            let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(userData).takeUnretainedValue()
            var hkID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hkID
            )
            if status == noErr && hkID.signature == 0x5444_4956 && hkID.id == 1 {
                DispatchQueue.main.async {
                    monitor.onSummonToggle?()
                }
                return noErr
            }
            return OSStatus(eventNotHandledErr)
        }
        InstallEventHandler(GetApplicationEventTarget(), callback, 1, &eventType, refcon, &carbonEventHandler)
    }

    private func registerCarbonHotkey() {
        unregisterCarbonHotkey()
        guard summonShortcut.kind == .key, let code = summonShortcut.keyCode else { return }
        let hkID = EventHotKeyID(signature: 0x5444_4956, id: 1) // "TDIV"
        let status = RegisterEventHotKey(
            UInt32(code),
            summonShortcut.modifiers.carbonFlags,
            hkID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        if status == noErr {
            Log.info("Registered Carbon hotkey: \(summonShortcut.displayName)")
        } else {
            Log.error("RegisterEventHotKey failed (status=\(status)) for \(summonShortcut.displayName); relying on CGEventTap if active")
        }
    }

    private func unregisterCarbonHotkey() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
    }

    // MARK: - CGEventTap (triple-Escape kill switch + non-Carbon shortcut combos)

    private func installEventTapIfPossible() {
        guard eventTap == nil else { return }
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(userInfo).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let tap = monitor.eventTap {
                    CGEvent.tapEnable(tap: tap, enable: true)
                }
                return Unmanaged.passUnretained(event)
            }
            // Ignore TinyDive's own synthetic events so synthetic Escape never triggers kill switch.
            if event.getIntegerValueField(.eventSourceUserData) == MacController.syntheticEventTag {
                return Unmanaged.passUnretained(event)
            }
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            if type == .keyDown && !isRepeat && keyCode == Int64(kVK_Escape) && !monitor.isCapturing {
                monitor.recordEscapePress()
            }
            return Unmanaged.passUnretained(event)
        }

        if let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: refcon
        ) {
            let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            self.eventTap = tap
            self.runLoopSource = src
            Log.info("CGEvent listenOnly tap active for triple-Escape kill switch")
        } else {
            Log.info("CGEvent tap unavailable (axTrusted=\(AXIsProcessTrusted())); using NSEvent monitor fallback for triple-Escape")
        }
    }

    private func installFallbackMonitors() {
        // Always keep NSEvent monitors active (deduped against CGEventTap in recordEscapePress),
        // because macOS can return a non-nil listenOnly CGEventTap that delivers no key events without TCC.
        globalEscMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, !self.isCapturing else { return }
            if event.keyCode == UInt16(kVK_Escape) && !event.isARepeat {
                self.recordEscapePress()
            }
        }

        // Local monitor catches shortcut capture AND Escape inside TinyDive's own panel (works without AX).
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            if self.isCapturing {
                return self.handleLocalCapture(event) ? nil : event
            }
            if event.type == .keyDown && event.keyCode == UInt16(kVK_Escape) && !event.isARepeat {
                self.recordEscapePress()
            }
            return event
        }
    }

    private func recordEscapePress() {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastEscapeTimestamp < escapeDedupWindow {
            return
        }
        lastEscapeTimestamp = now
        escapeTimestamps = escapeTimestamps.filter { now - $0 <= doubleEscapeWindow }
        escapeTimestamps.append(now)
        if escapeTimestamps.count >= 2 {
            escapeTimestamps.removeAll()
            Log.killSwitch("Double Escape detected (\(String(format: "%.2f", doubleEscapeWindow))s window)")
            DispatchQueue.main.async { [weak self] in
                self?.onTripleEscapeKill?()
            }
        }
    }

    private func startTrustPolling() {
        trustPollTimer?.invalidate()
        trustPollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refreshPermissions()
        }
    }

    // MARK: - Shortcut Capture

    private func resetCaptureState() {
        captureMods = []
        captureKeyCode = nil
    }

    private func handleLocalCapture(_ event: NSEvent) -> Bool {
        if event.type == .flagsChanged {
            var mods: ShortcutModifiers = []
            if event.modifierFlags.contains(.control) { mods.insert(.control) }
            if event.modifierFlags.contains(.option)  { mods.insert(.option) }
            if event.modifierFlags.contains(.shift)   { mods.insert(.shift) }
            if event.modifierFlags.contains(.command) { mods.insert(.command) }
            captureMods = mods
            if let code = captureKeyCode {
                onCapturePreview?(ShortcutSpec(kind: .key, keyCode: code, modifiers: mods))
            }
            return true
        }
        if event.type == .keyDown {
            let code = Int64(event.keyCode)
            var mods: ShortcutModifiers = []
            if event.modifierFlags.contains(.control) { mods.insert(.control) }
            if event.modifierFlags.contains(.option)  { mods.insert(.option) }
            if event.modifierFlags.contains(.shift)   { mods.insert(.shift) }
            if event.modifierFlags.contains(.command) { mods.insert(.command) }

            if code == Int64(kVK_Escape) && mods.isEmpty {
                resetCaptureState()
                onCaptureEscape?()
                return true
            }
            guard !mods.isEmpty || isFunctionKey(code) else {
                // Require at least one modifier (or F-key) for global summon shortcut so normal typing isn't hijacked.
                return true
            }
            let spec = ShortcutSpec(kind: .key, keyCode: code, modifiers: mods)
            captureKeyCode = code
            captureMods = mods
            onCapturePreview?(nil)
            onCaptureComplete?(spec)
            return true
        }
        return false
    }

    private func isFunctionKey(_ code: Int64) -> Bool {
        let fnCodes: Set<Int64> = [
            122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111,
            105, 107, 113, 106, 64, 79, 80, 90,
        ]
        return fnCodes.contains(code)
    }
}
