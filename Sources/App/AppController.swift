import AppKit
import Carbon.HIToolbox
import SwiftUI

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    let state = AppState()
    private let captureModel = ShortcutCaptureModel()
    private let safety = SafetyGuard.shared
    private let controller = MacController()
    private let agent = AgentBridge()
    private let voice = VoiceBridge()
    private let silence = SilenceDetector()
    private let hotkey = HotkeyMonitor()
    private lazy var overlay = OverlayPanelController(state: state)
    private var socketServer: UnixSocketServer?

    private var statusItem: NSStatusItem?
    private let menu = NSMenu()
    private var settingsWindow: NSWindow?
    private var autoHideTimer: Timer?
    private var controlClickMonitor: Any?
    private var localKeyDismissMonitor: Any?
    private var didReceiveMCPResponseInRun = false
    private var previousExternalApp: NSRunningApplication?
    private let ownBundleId = Bundle.main.bundleIdentifier ?? "com.tinydive.app"
    private var pendingStartAfterPermission = false
    private var didRetryUnexpectedCancel = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        try? TinyDivePaths.ensureDirectories()
        AppPreferences.load(into: state)

        let exe = Bundle.main.executablePath ?? "unknown"
        Log.info("=== TinyDive launched (voice-first orb mode) === pid=\(ProcessInfo.processInfo.processIdentifier) exe=\(exe)")
        refreshPermissionSnapshot()

        setupOverlay()
        setupSilenceDetector()
        setupVoiceCancelRecovery()
        setupSafetyCallback()
        setupMenuBar()
        setupHotkey()
        setupMonitors()
        startSocketServer()

        // Immediately show the upper-middle floating logo icon.
        overlay.showPassive()

        // Request mic permission only once if undetermined (needed for hands-free silence auto-stop).
        if SilenceDetector.authStatus == .notDetermined {
            SilenceDetector.requestPermission { [weak self] _ in
                self?.refreshPermissionSnapshot()
                self?.startAutoListening()
            }
        } else {
            // Automatically begin listening as soon as TinyDive opens — zero typing needed.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.startAutoListening()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        Log.info("=== TinyDive shutting down ===")
        autoHideTimer?.invalidate()
        if let mon = controlClickMonitor {
            NSEvent.removeMonitor(mon)
            controlClickMonitor = nil
        }
        if let mon = localKeyDismissMonitor {
            NSEvent.removeMonitor(mon)
            localKeyDismissMonitor = nil
        }
        silence.stop()
        voice.cancelDictation()
        safety.triggerKillSwitch(reason: "App quitting")
        hotkey.stop()
        socketServer?.stop()
    }

    // MARK: - Setup

    private func setupOverlay() {
        overlay.onOrbClick = { [weak self] in
            self?.handlePrimaryTrigger()
        }
        overlay.onBubbleClick = { [weak self] in
            guard let self else { return }
            self.autoHideTimer?.invalidate()
            self.state.clearBubble()
        }
        overlay.onMenuAction = { [weak self] action in
            guard let self else { return }
            switch action {
            case .listen: self.handlePrimaryTrigger()
            case .stop: self.triggerKillSwitch(reason: "Orb menu Stop")
            case .language(let lang): self.setVoiceLanguage(lang)
            case .toggleAutoHide: self.toggleAutoHide(!self.state.autoHideAfterResponse)
            case .openSettings: self.showSettingsWindow()
            case .openLog: NSWorkspace.shared.open(TinyDivePaths.logFileURL)
            case .hide: self.overlay.hide()
            case .quit: NSApp.terminate(nil)
            }
        }
    }

    private func setupSilenceDetector() {
        silence.onLevel = { [weak self] level in
            self?.state.audioLevel = level
        }
        silence.onSpeechFinished = { [weak self] in
            guard let self, self.state.isListening else { return }
            Log.info("Auto-stop after silence")
            self.finishListeningAndExecute()
        }
        silence.onNoSpeechTimeout = { [weak self] in
            guard let self, self.state.isListening else { return }
            Log.info("No speech detected; returning orb to idle")
            self.cancelListening()
        }
    }

    private func setupVoiceCancelRecovery() {
        voice.onUnexpectedCancel = { [weak self] in
            guard let self, self.state.isListening else { return }
            if !self.didRetryUnexpectedCancel {
                self.didRetryUnexpectedCancel = true
                Log.info("Retrying TinyDictate start once after unexpected cancel")
                self.silence.stop()
                self.state.audioLevel = 0
                self.overlay.focusHiddenCatcher()
                let trig = self.state.summonShortcut.keyCode.map { CGKeyCode($0) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    guard let self, self.state.isListening else { return }
                    self.voice.startDictation(triggerKeyCode: trig) { [weak self] started, _ in
                        guard let self, self.state.isListening else { return }
                        if started {
                            _ = self.silence.start()
                        } else {
                            self.cancelListening()
                        }
                    }
                }
            } else {
                Log.info("TinyDictate cancelled twice; returning to idle with notice")
                self.cancelListening()
                self.state.showReplyBubble("Dictation interrupted — tap orb to try again.", isError: false)
                self.overlay.showPassive()
            }
        }
    }

    private func setupSafetyCallback() {
        safety.onKillTriggered = { [weak self] reason in
            guard let self else { return }
            self.autoHideTimer?.invalidate()
            self.silence.stop()
            self.voice.cancelDictation()
            self.state.isListening = false
            self.state.audioLevel = 0
            self.state.hiddenCatcherText = ""
            self.setStatus(.stopped, "Stopped")
            self.state.showReplyBubble("Stopped (\(reason))", isError: false)
            self.overlay.showPassive()
            self.scheduleAutoHideIfEnabled()
            self.rebuildMenu()
        }
    }

    private func setupHotkey() {
        hotkey.summonShortcut = state.summonShortcut
        hotkey.onSummonToggle = { [weak self] in
            guard let self else { return }
            Log.info("Summon hotkey pressed")
            let code = self.state.summonShortcut.keyCode.map { CGKeyCode($0) }
            self.handlePrimaryTrigger(triggerKeyCode: code)
        }
        hotkey.onTripleEscapeKill = { [weak self] in
            self?.triggerKillSwitch(reason: "Escape pressed twice")
        }
        hotkey.onTrustChanged = { [weak self] trusted in
            guard let self else { return }
            self.refreshPermissionSnapshot()
            self.rebuildMenu()
            if trusted && self.pendingStartAfterPermission {
                self.pendingStartAfterPermission = false
                self.startAutoListening()
            }
        }
        hotkey.start()
    }

    private func setupMonitors() {
        // When TinyDictate uses Hold Left Control, clicking the orb while Control is synthetically held
        // arrives as Control+Click / rightMouseDown. Intercept it cleanly to finish & execute dictation.
        controlClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.voice.isRecordingViaBridge, self.voice.isHoldingControlModifier else {
                return event
            }
            if event.window == self.overlay.panel {
                self.finishListeningAndExecute()
                return nil
            }
            return event
        }

        // Single Escape cancels listening or clears the reply bubble when idle.
        // While thinking/acting, keep panel alive so triple-Escape always triggers the kill switch.
        localKeyDismissMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, !self.hotkey.isCapturing else { return event }
            if event.window == self.overlay.panel && event.keyCode == UInt16(kVK_Escape) && !event.isARepeat {
                if self.state.isListening {
                    self.cancelListening()
                } else if !self.state.isBusy {
                    self.state.clearBubble()
                    self.restorePreviousApp()
                }
                return nil
            }
            return event
        }
    }

    private func startSocketServer() {
        let server = UnixSocketServer(path: TinyDivePaths.socketURL.path) { [weak self] req in
            guard let self else { return .error("App shutting down.") }
            return self.controller.handle(
                request: req,
                onShowResponse: { [weak self] text, append in
                    self?.handleMCPShowResponse(text: text, append: append)
                },
                onShowStatus: { [weak self] kind, message in
                    self?.handleMCPShowStatus(kind: kind, message: message)
                }
            )
        }
        do {
            try server.start()
            self.socketServer = server
        } catch {
            Log.error("Failed to start UnixSocketServer: \(error.localizedDescription)")
            state.showReplyBubble("Bridge socket error: \(error.localizedDescription)", isError: true)
            overlay.showPassive()
        }
    }

    // MARK: - Autonomous Voice Loop

    private func handlePrimaryTrigger(triggerKeyCode: CGKeyCode? = nil) {
        autoHideTimer?.invalidate()
        overlay.showPassive()
        if state.isListening {
            finishListeningAndExecute()
        } else if state.statusKind == .thinking || state.statusKind == .acting {
            triggerKillSwitch(reason: "Stopped by user")
        } else {
            startAutoListening(triggerKeyCode: triggerKeyCode)
        }
    }

    private func startAutoListening(triggerKeyCode: CGKeyCode? = nil) {
        autoHideTimer?.invalidate()
        refreshPermissionSnapshot()

        // Remember whatever app the user was working in so we restore focus right after listening.
        if let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier != ownBundleId {
            previousExternalApp = front
        }

        didRetryUnexpectedCancel = false
        state.hiddenCatcherText = ""
        state.clearBubble()
        overlay.showPassive()

        guard voice.isTinyDictateInstalled else {
            setStatus(.error, "TinyDictate missing")
            state.showReplyBubble("TinyDictate.app not found in ~/Applications.", isError: true)
            return
        }

        guard AXIsProcessTrusted() || CGPreflightPostEventAccess() else {
            pendingStartAfterPermission = true
            setStatus(.idle, "Accessibility needed")
            state.showReplyBubble("Enable Accessibility for TinyDive to auto-listen.", isError: false)
            scheduleAutoHideIfEnabled()
            return
        }

        pendingStartAfterPermission = false
        setStatus(.listening, "Listening…")
        state.isListening = true
        // Focus the 1×1 invisible text catcher inside the transparent orb window so TinyDictate
        // never types spoken text onto the screen or into the user's open apps.
        overlay.focusHiddenCatcher()

        voice.startDictation(triggerKeyCode: triggerKeyCode) { [weak self] started, errorMsg in
            guard let self else { return }
            if !started {
                self.state.isListening = false
                self.state.audioLevel = 0
                self.restorePreviousApp()
                self.setStatus(.error, "Voice error")
                self.state.showReplyBubble(errorMsg ?? "Could not start voice input.", isError: true)
                return
            }
            // Start silence detector so speaking naturally + pausing auto-submits hands-free.
            _ = self.silence.start()
        }
    }

    private func finishListeningAndExecute() {
        guard state.isListening else { return }
        silence.stop()
        state.isListening = false
        state.audioLevel = 0
        setStatus(.thinking, "Thinking…")

        let backupText = { [weak self] in
            self?.state.hiddenCatcherText ?? ""
        }

        voice.stopAndFetchTranscript(fallbackText: backupText) { [weak self] transcript in
            guard let self else { return }
            self.state.hiddenCatcherText = ""
            self.restorePreviousApp()

            let clean = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else {
                Log.info("Empty transcript; returning to idle orb")
                self.setStatus(.idle, "Ready")
                self.state.clearBubble()
                return
            }
            self.executeVoiceCommand(clean)
        }
    }

    private func cancelListening() {
        silence.stop()
        voice.cancelDictation()
        state.isListening = false
        state.audioLevel = 0
        state.hiddenCatcherText = ""
        restorePreviousApp()
        setStatus(.idle, "Ready")
        state.clearBubble()
    }

    private func restorePreviousApp() {
        guard let prev = previousExternalApp, !prev.isTerminated else { return }
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == ownBundleId {
            prev.activate(options: [])
        }
    }

    private func executeVoiceCommand(_ command: String) {
        autoHideTimer?.invalidate()
        let gen = safety.beginNewRun()
        didReceiveMCPResponseInRun = false
        state.clearBubble()
        state.recordHistory(prompt: command, response: "", isError: false)
        setStatus(.thinking, "Thinking…")
        Log.info("Voice request (gen=\(gen), chars=\(command.count)): \"\(command.replacingOccurrences(of: "\n", with: "\\n"))\"")

        var streamed = ""
        agent.send(
            userPrompt: command,
            model: state.selectedModel,
            runGeneration: gen,
            onStatus: { [weak self] kind, msg in
                guard let self, self.safety.isRunActive(gen) else { return }
                self.setStatus(kind, msg)
                if kind == .acting && !msg.isEmpty {
                    self.state.showStatusBubble(msg)
                    self.overlay.showPassive()
                }
            },
            onStreamDelta: { [weak self] delta in
                guard let self, self.safety.isRunActive(gen) else { return }
                streamed += delta
                if !self.didReceiveMCPResponseInRun {
                    let trimmed = streamed.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        self.state.showReplyBubble(trimmed, append: false, isError: false)
                        self.overlay.showPassive()
                    }
                }
            },
            onComplete: { [weak self] result in
                guard let self, self.safety.isRunActive(gen) else { return }
                switch result {
                case .success(let reply):
                    if !self.didReceiveMCPResponseInRun {
                        let clean = reply.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !clean.isEmpty {
                            self.state.showReplyBubble(clean, append: false, isError: false)
                            self.state.updateLastHistoryResponse(clean, isError: false)
                        }
                    } else if let current = self.state.bubbleText {
                        self.state.updateLastHistoryResponse(current, isError: false)
                    }
                    self.setStatus(.done, "Done")
                    self.overlay.showPassive()
                    self.scheduleAutoHideIfEnabled()
                case .failure(let err):
                    let msg = err.localizedDescription
                    self.state.showReplyBubble(msg, append: false, isError: true)
                    self.state.updateLastHistoryResponse(msg, isError: true)
                    self.setStatus(.error, "Error")
                    self.overlay.showPassive()
                    self.scheduleAutoHideIfEnabled()
                }
            }
        )
    }

    // MARK: - MCP Callbacks

    private func handleMCPShowResponse(text: String, append: Bool) {
        didReceiveMCPResponseInRun = true
        state.showReplyBubble(text, append: append, isError: false)
        state.updateLastHistoryResponse(state.bubbleText ?? text, isError: false)
        overlay.showPassive()
        scheduleAutoHideIfEnabled()
    }

    private func handleMCPShowStatus(kind: AssistantStatusKind, message: String) {
        let display = message.isEmpty ? kind.label : message
        setStatus(kind, display)
        if kind == .acting && !message.isEmpty {
            state.showStatusBubble(display)
        } else if kind == .done {
            if state.bubbleIsStatusOnly {
                state.clearBubble()
            }
            scheduleAutoHideIfEnabled()
        }
        overlay.showPassive()
    }

    private func scheduleAutoHideIfEnabled() {
        autoHideTimer?.invalidate()
        guard state.autoHideAfterResponse else { return }
        let charCount = state.bubbleText?.count ?? 0
        // Keep short replies visible ~4.5s and longer multi-line replies up to ~8.5s.
        let delay = min(8.5, max(4.5, 3.5 + Double(charCount) / 35.0))
        autoHideTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.state.isBusy else { return }
                self.state.clearBubble()
            }
        }
    }

    private func triggerKillSwitch(reason: String) {
        safety.triggerKillSwitch(reason: reason)
    }

    // MARK: - Preferences

    private func setVoiceLanguage(_ lang: VoiceLanguage) {
        state.voiceLanguage = lang
        AppPreferences.saveLanguage(lang)
        voice.setLanguage(lang) { [weak self] ok, msg in
            guard let self else { return }
            self.state.showReplyBubble(msg, isError: !ok)
            self.overlay.showPassive()
            self.scheduleAutoHideIfEnabled()
            self.rebuildMenu()
        }
    }

    private func toggleAutoHide(_ value: Bool) {
        state.autoHideAfterResponse = value
        AppPreferences.saveAutoHide(value)
        if !value { autoHideTimer?.invalidate() }
        rebuildMenu()
    }

    private func toggleStartAtLogin(_ value: Bool) {
        let actual = AppPreferences.setStartAtLogin(value)
        state.startAtLogin = actual
        if actual != value {
            state.showReplyBubble("Check System Settings → General → Login Items.", isError: true)
            overlay.showPassive()
        }
        rebuildMenu()
    }

    private func setModel(_ model: String) {
        state.selectedModel = model
        AppPreferences.saveModel(model)
        rebuildMenu()
    }

    private func refreshPermissionSnapshot() {
        state.hasAccessibility = AXIsProcessTrusted()
        state.hasInputMonitoring = CGPreflightListenEventAccess()
        state.hasScreenRecording = CGPreflightScreenCaptureAccess()
        state.hasMicrophone = SilenceDetector.isAuthorized
        state.tinyDictateAvailable = voice.isTinyDictateInstalled
        state.tinyDictateShortcutLabel = voice.currentShortcutLabel
    }

    private func setStatus(_ kind: AssistantStatusKind, _ message: String) {
        state.statusKind = kind
        state.statusMessage = message
        updateStatusIcon()
    }

    // MARK: - Settings Window

    func showSettingsWindow() {
        refreshPermissionSnapshot()
        let view = SettingsView(
            state: state,
            capture: captureModel,
            onStartCapture: { [weak self] in self?.beginShortcutCapture() },
            onStopCapture: { [weak self] in self?.endShortcutCapture() },
            onSelectLanguage: { [weak self] lang in self?.setVoiceLanguage(lang) },
            onToggleAutoHide: { [weak self] v in self?.toggleAutoHide(v) },
            onToggleStartAtLogin: { [weak self] v in self?.toggleStartAtLogin(v) },
            onSelectModel: { [weak self] m in self?.setModel(m) },
            onOpenAccessibility: {
                _ = HotkeyMonitor.promptAccessibility()
                HotkeyMonitor.openAccessibilitySettings()
            },
            onOpenInputMonitoring: {
                _ = CGRequestListenEventAccess()
                HotkeyMonitor.openInputMonitoringSettings()
            },
            onOpenScreenRecording: {
                _ = HotkeyMonitor.promptScreenRecording()
                HotkeyMonitor.openScreenRecordingSettings()
            },
            onOpenMicrophone: {
                if SilenceDetector.authStatus == .notDetermined {
                    SilenceDetector.requestPermission { [weak self] _ in self?.refreshPermissionSnapshot() }
                } else {
                    HotkeyMonitor.openMicrophoneSettings()
                }
            },
            onOpenLog: {
                NSWorkspace.shared.open(TinyDivePaths.logFileURL)
            }
        )
        let hosting = NSHostingController(rootView: view)
        let win: NSWindow
        if let existing = settingsWindow {
            existing.contentViewController = hosting
            win = existing
        } else {
            win = NSWindow(contentViewController: hosting)
            win.title = "TinyDive — Settings"
            win.styleMask = [.titled, .closable]
            win.isReleasedWhenClosed = false
            win.delegate = self
            settingsWindow = win
        }
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        if let win = notification.object as? NSWindow, win == settingsWindow {
            endShortcutCapture()
        }
    }

    private func beginShortcutCapture() {
        captureModel.isRecording = true
        captureModel.preview = nil
        captureModel.errorMessage = nil
        hotkey.onCapturePreview = { [weak self] spec in
            self?.captureModel.preview = spec
        }
        hotkey.onCaptureComplete = { [weak self] spec in
            guard let self else { return }
            self.state.summonShortcut = spec
            AppPreferences.saveShortcut(spec)
            self.hotkey.summonShortcut = spec
            self.endShortcutCapture()
            self.rebuildMenu()
        }
        hotkey.onCaptureEscape = { [weak self] in
            self?.endShortcutCapture()
        }
        hotkey.isCapturing = true
    }

    private func endShortcutCapture() {
        hotkey.isCapturing = false
        hotkey.onCapturePreview = nil
        hotkey.onCaptureComplete = nil
        hotkey.onCaptureEscape = nil
        captureModel.isRecording = false
        captureModel.preview = nil
    }

    // MARK: - Menu Bar

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.statusItem = item
        menu.delegate = self
        item.menu = menu
        updateStatusIcon()
        rebuildMenu()
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let symbolName: String
        var color: NSColor?
        switch state.statusKind {
        case .listening:
            symbolName = "record.circle.fill"
            color = .systemRed
        case .thinking, .acting:
            symbolName = "ellipsis.circle.fill"
            color = .systemOrange
        case .error:
            symbolName = "exclamationmark.circle.fill"
            color = .systemRed
        default:
            symbolName = "waveform.circle"
            color = nil
        }
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "TinyDive")
        if let color {
            let cfg = NSImage.SymbolConfiguration(paletteColors: [color])
            button.image = img?.withSymbolConfiguration(cfg)
            button.image?.isTemplate = false
        } else {
            img?.isTemplate = true
            button.image = img
        }
        button.toolTip = "TinyDive — \(state.statusMessage) (\(state.summonShortcut.displayName))"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshPermissionSnapshot()
        rebuildMenu()
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        let statusLine = NSMenuItem(title: "Status: \(state.statusMessage)", action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        menu.addItem(statusLine)

        let listenTitle = state.isListening ? "Finish Speaking & Run (\(state.summonShortcut.compactSymbols))" : "Listen Now (\(state.summonShortcut.compactSymbols))"
        let listenItem = NSMenuItem(title: listenTitle, action: #selector(menuListen), keyEquivalent: "")
        listenItem.target = self
        menu.addItem(listenItem)

        let stopItem = NSMenuItem(title: "Stop Current Task (Esc ×2)", action: #selector(menuStop), keyEquivalent: "")
        stopItem.target = self
        stopItem.isEnabled = state.isBusy
        menu.addItem(stopItem)

        let orbToggle = NSMenuItem(title: overlay.isVisible ? "Hide Floating Icon" : "Show Floating Icon", action: #selector(menuToggleOrb), keyEquivalent: "")
        orbToggle.target = self
        menu.addItem(orbToggle)

        if !state.history.isEmpty {
            let histRoot = NSMenuItem(title: "Recent Replies", action: nil, keyEquivalent: "")
            let histSub = NSMenu()
            for item in state.history.reversed() {
                let snippet = String(item.response.prefix(48)).replacingOccurrences(of: "\n", with: " ")
                let title = snippet.isEmpty ? "(No reply)" : snippet
                let row = NSMenuItem(title: title, action: #selector(menuReplayBubble(_:)), keyEquivalent: "")
                row.target = self
                row.representedObject = item.response
                histSub.addItem(row)
            }
            histRoot.submenu = histSub
            menu.addItem(histRoot)
        }

        menu.addItem(.separator())

        let langRoot = NSMenuItem(title: "Voice Language", action: nil, keyEquivalent: "")
        let langSub = NSMenu()
        for lang in VoiceLanguage.allCases {
            let item = NSMenuItem(title: lang.displayName, action: #selector(menuPickLanguage(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = lang.rawValue
            item.state = (state.voiceLanguage == lang) ? .on : .off
            langSub.addItem(item)
        }
        langRoot.submenu = langSub
        menu.addItem(langRoot)

        let autoHideItem = NSMenuItem(title: "Auto-Hide Replies", action: #selector(menuToggleAutoHide), keyEquivalent: "")
        autoHideItem.target = self
        autoHideItem.state = state.autoHideAfterResponse ? .on : .off
        menu.addItem(autoHideItem)

        let loginItem = NSMenuItem(title: "Start at Login", action: #selector(menuToggleStartAtLogin), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = state.startAtLogin ? .on : .off
        menu.addItem(loginItem)

        menu.addItem(.separator())

        if !state.hasAccessibility {
            let axItem = NSMenuItem(title: "Grant Accessibility Permission…", action: #selector(menuOpenAX), keyEquivalent: "")
            axItem.target = self
            menu.addItem(axItem)
        }
        if !state.hasInputMonitoring {
            let imItem = NSMenuItem(title: "Grant Input Monitoring…", action: #selector(menuOpenIM), keyEquivalent: "")
            imItem.target = self
            menu.addItem(imItem)
        }
        if !state.hasScreenRecording {
            let scItem = NSMenuItem(title: "Grant Screen Recording Permission…", action: #selector(menuOpenScreen), keyEquivalent: "")
            scItem.target = self
            menu.addItem(scItem)
        }

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(menuOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let logItem = NSMenuItem(title: "Open Action Log…", action: #selector(menuOpenLog), keyEquivalent: "")
        logItem.target = self
        menu.addItem(logItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit TinyDive", action: #selector(menuQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func menuListen() { handlePrimaryTrigger() }
    @objc private func menuStop() { triggerKillSwitch(reason: "Menu bar Stop") }
    @objc private func menuToggleOrb() {
        if overlay.isVisible {
            overlay.hide()
        } else {
            overlay.showPassive()
        }
    }
    @objc private func menuReplayBubble(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        state.showReplyBubble(text, isError: false)
        overlay.showPassive()
    }
    @objc private func menuPickLanguage(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let lang = VoiceLanguage(rawValue: raw) else { return }
        setVoiceLanguage(lang)
    }
    @objc private func menuToggleAutoHide() { toggleAutoHide(!state.autoHideAfterResponse) }
    @objc private func menuToggleStartAtLogin() { toggleStartAtLogin(!state.startAtLogin) }
    @objc private func menuOpenAX() {
        _ = HotkeyMonitor.promptAccessibility()
        HotkeyMonitor.openAccessibilitySettings()
    }
    @objc private func menuOpenIM() {
        _ = CGRequestListenEventAccess()
        HotkeyMonitor.openInputMonitoringSettings()
    }
    @objc private func menuOpenScreen() {
        _ = HotkeyMonitor.promptScreenRecording()
        HotkeyMonitor.openScreenRecordingSettings()
    }
    @objc private func menuOpenSettings() { showSettingsWindow() }
    @objc private func menuOpenLog() { NSWorkspace.shared.open(TinyDivePaths.logFileURL) }
    @objc private func menuQuit() { NSApp.terminate(nil) }
}
