import AppKit
import Foundation

// Offline self-test verifying SafetyGuard kill switch interrupts in-flight wait and blocks subsequent actions.
if CommandLine.arguments.contains("--selftest-safety") {
    let safety = SafetyGuard.shared
    let ctrl = MacController()
    _ = safety.beginNewRun()
    let sem = DispatchSemaphore(value: 0)
    var waitResp: BridgeResponse?
    let t0 = CFAbsoluteTimeGetCurrent()
    DispatchQueue.global().async {
        waitResp = ctrl.handle(
            request: BridgeRequest(tool: "wait", arguments: ["milliseconds": .number(10000)]),
            onShowResponse: { _, _ in },
            onShowStatus: { _, _ in }
        )
        sem.signal()
    }
    Thread.sleep(forTimeInterval: 0.25)
    safety.triggerKillSwitch(reason: "selftest")
    _ = sem.wait(timeout: .now() + 2.0)
    let dt = CFAbsoluteTimeGetCurrent() - t0
    let followUp = ctrl.handle(
        request: BridgeRequest(tool: "click", arguments: ["x": .number(10), "y": .number(10)]),
        onShowResponse: { _, _ in },
        onShowStatus: { _, _ in }
    )
    let waitMsg = waitResp?.content.first?.text ?? "nil"
    let followMsg = followUp.content.first?.text ?? "nil"
    // Also verify Saydo-inspired mouse-takeover brake triggers when cursor moves > 25 px.
    _ = safety.beginNewRun()
    safety.recordSyntheticCursor(CGPoint(x: 100, y: 100))
    let takeoverMsg = safety.checkMouseTakeover(currentLocation: CGPoint(x: 160, y: 100))
    let takeoverOK = (takeoverMsg != nil) && safety.isKilled
    print(String(format: "wait_elapsed=%.3fs wait_isError=%@ wait_msg=%@", dt, "\(waitResp?.isError ?? false)", waitMsg))
    print("followup_isError=\(followUp.isError) followup_msg=\(followMsg)")
    print("mouse_takeover_ok=\(takeoverOK) msg=\(takeoverMsg ?? "nil")")
    let ok = (waitResp?.isError == true) && dt < 1.5 && followUp.isError && takeoverOK
    exit(ok ? 0 : 1)
}

// Single-instance guard.
if let bundleId = Bundle.main.bundleIdentifier {
    let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
        .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
    if !others.isEmpty {
        exit(0)
    }
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppController() }
app.delegate = delegate
app.run()
