import CoreGraphics
import Foundation

/// Enforces non-negotiable safety rules and owns the kill-switch state.
final class SafetyGuard {
    static let shared = SafetyGuard()

    private let lock = NSLock()
    private var killed = false
    private var generation: UInt64 = 0
    private var activeAgentProcess: Process?
    private var activeActionProcess: Process?
    /// Last cursor coordinate placed by TinyDive itself (for Saydo-inspired mouse-takeover brake).
    private var lastSyntheticCursorPos: CGPoint?
    static let takeoverThresholdPx: CGFloat = 25.0

    var onKillTriggered: ((String) -> Void)?

    var isKilled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return killed
    }

    var currentGeneration: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    func beginNewRun() -> UInt64 {
        lock.lock()
        killed = false
        lastSyntheticCursorPos = nil
        generation &+= 1
        let gen = generation
        lock.unlock()
        return gen
    }

    func recordSyntheticCursor(_ point: CGPoint) {
        lock.lock()
        lastSyntheticCursorPos = point
        lock.unlock()
    }

    func clearSyntheticCursor() {
        lock.lock()
        lastSyntheticCursorPos = nil
        lock.unlock()
    }

    /// Borrowed from Saydo (MIT, copyright Shahan): if the user moved the mouse more than 25 px
    /// away from where TinyDive left it, pause/halt control immediately.
    func checkMouseTakeover(currentLocation: CGPoint) -> String? {
        lock.lock()
        let expected = lastSyntheticCursorPos
        lock.unlock()
        guard let expected else { return nil }
        let dx = abs(currentLocation.x - expected.x)
        let dy = abs(currentLocation.y - expected.y)
        if max(dx, dy) > Self.takeoverThresholdPx {
            let reason = "Mouse moved by user — control paused"
            triggerKillSwitch(reason: reason)
            return "PAUSED (MOUSE TAKEOVER): You moved the mouse (\(Int(max(dx, dy))) px), so TinyDive stopped acting."
        }
        return nil
    }

    func isRunActive(_ gen: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !killed && generation == gen
    }

    func registerAgentProcess(_ proc: Process?) {
        lock.lock()
        activeAgentProcess = proc
        lock.unlock()
    }

    func registerActionProcess(_ proc: Process?) {
        lock.lock()
        activeActionProcess = proc
        lock.unlock()
    }

    func triggerKillSwitch(reason: String) {
        lock.lock()
        killed = true
        lastSyntheticCursorPos = nil
        generation &+= 1
        let agentProc = activeAgentProcess
        let actionProc = activeActionProcess
        activeAgentProcess = nil
        activeActionProcess = nil
        let callback = onKillTriggered
        lock.unlock()

        Log.killSwitch("Triggered: \(reason)")
        terminateProcessTree(actionProc)
        terminateProcessTree(agentProc)
        DispatchQueue.main.async {
            callback?(reason)
        }
    }

    func checkAllowedControlAction() -> String? {
        if isKilled {
            return "BLOCKED: Kill switch is active. All computer control is halted until the user starts a new request."
        }
        return nil
    }

    /// Blocks clearly destructive, credential-touching, settings-changing, or outward-sending AppleScript.
    func checkAppleScript(_ script: String) -> String? {
        let lower = script.lowercased()
        let blockedPatterns: [(String, String)] = [
            ("delete ", "deleting items/files via AppleScript is blocked"),
            ("move to trash", "moving items to Trash is blocked"),
            ("empty trash", "emptying Trash is blocked"),
            ("empty the trash", "emptying Trash is blocked"),
            ("rm -", "shell file deletion is blocked"),
            ("rm ", "shell file deletion is blocked"),
            ("sudo ", "privileged commands (sudo) are blocked"),
            ("keychain", "Keychain access is blocked"),
            ("security find-", "reading secrets/passwords is blocked"),
            ("password", "interacting with passwords is blocked"),
            ("system settings", "changing System Settings is blocked"),
            ("system preferences", "changing System Preferences is blocked"),
            ("tell application \"mail\"", "sending/controlling Mail is blocked without explicit user handling"),
            ("tell application \"messages\"", "sending/controlling Messages is blocked without explicit user handling"),
            ("send outgoing", "sending outgoing messages/emails is blocked"),
            ("shut down", "shutting down the Mac is blocked"),
            ("to restart", "restarting the Mac is blocked"),
            ("to sleep", "putting the Mac to sleep is blocked"),
            ("erase ", "erasing data is blocked"),
            ("mkfs", "disk formatting is blocked"),
        ]

        // Allow harmless "password" mention only? No — strict refusal per user safety rules.
        for (pattern, reason) in blockedPatterns {
            if lower.contains(pattern) {
                Log.safety("Blocked run_applescript pattern='\(pattern)' reason='\(reason)'")
                return "SAFETY BLOCK: \(reason). Stop immediately and ask the user in the floating window."
            }
        }
        return nil
    }

    /// Also rejects typing obvious destructive shell commands? Keep focused on password fields in MacController.
    private func terminateProcessTree(_ process: Process?) {
        guard let process, process.isRunning else { return }
        let pid = process.processIdentifier
        // Send SIGTERM to process group first, then direct PID, escalating to SIGKILL quickly.
        kill(-pid, SIGTERM)
        kill(pid, SIGTERM)
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.25) {
            if process.isRunning {
                kill(-pid, SIGKILL)
                kill(pid, SIGKILL)
            }
        }
    }
}
