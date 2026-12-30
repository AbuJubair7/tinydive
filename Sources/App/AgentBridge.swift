import Foundation

/// Invokes Antigravity's own CLI (`agy -p --output-format stream-json --no-server`) on demand
/// using the user's already signed-in Antigravity account (zero API keys, zero idle RAM).
/// - Face & UI updates: `tinydive` MCP server (`show_status`, `show_response`, `run_applescript`, fallback `screenshot(grid: true)`)
/// - Hands & eyes backend: `munim-computer-use` MCP server (accessibility element IDs, background input, `run_steps` batching)
final class AgentBridge {
    private let agyPath: String = {
        let candidates = [
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy").path,
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
        ]
        return candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) ?? "agy"
    }()

    private var lastConversationId: String?
    private let safety = SafetyGuard.shared

    var currentConversationId: String? { lastConversationId }

    func resetConversation() {
        lastConversationId = nil
        Log.info("AgentBridge conversation reset")
    }

    func send(
        userPrompt: String,
        model: String,
        runGeneration: UInt64,
        onStatus: @escaping (AssistantStatusKind, String) -> Void,
        onStreamDelta: @escaping (String) -> Void,
        onComplete: @escaping (Result<String, Error>) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            self.runTurn(
                userPrompt: userPrompt,
                model: model,
                runGeneration: runGeneration,
                onStatus: onStatus,
                onStreamDelta: onStreamDelta,
                onComplete: onComplete
            )
        }
    }

    private func runTurn(
        userPrompt: String,
        model: String,
        runGeneration: UInt64,
        onStatus: @escaping (AssistantStatusKind, String) -> Void,
        onStreamDelta: @escaping (String) -> Void,
        onComplete: @escaping (Result<String, Error>) -> Void
    ) {
        try? TinyDivePaths.ensureDirectories()
        let turnStart = CFAbsoluteTimeGetCurrent()
        Log.info("AgentBridge start model=\(model) conv=\(lastConversationId ?? "new") prompt=\"\(userPrompt.replacingOccurrences(of: "\n", with: "\\n"))\"")

        let isNew = (lastConversationId == nil)
        let promptText = isNew ? Self.systemInstructions + "\n\nUser request: " + userPrompt : userPrompt

        // Scoped allowlist: ONLY TinyDive UI/AppleScript/grid-fallback tools + safe munim-computer-use hands/eyes tools.
        // Excludes run_script, quit_app, browser_evaluate, voice_control, listen, speak, and never passes --dangerously-skip-permissions.
        let allowedTools = [
            // TinyDive face & fallback
            "mcp(tinydive/show_response)",
            "mcp(tinydive/show_status)",
            "mcp(tinydive/screenshot)",
            "mcp(tinydive/accessibility_tree)",
            "mcp(tinydive/click)",
            "mcp(tinydive/double_click)",
            "mcp(tinydive/right_click)",
            "mcp(tinydive/type_text)",
            "mcp(tinydive/press_key)",
            "mcp(tinydive/scroll)",
            "mcp(tinydive/open_app)",
            "mcp(tinydive/run_applescript)",
            "mcp(tinydive/clipboard_read)",
            "mcp(tinydive/clipboard_write)",
            "mcp(tinydive/wait)",
            // munim-computer-use hands & eyes backend (accessibility-first + run_steps batching)
            "mcp(munim-computer-use/list_apps)",
            "mcp(munim-computer-use/get_app_state)",
            "mcp(munim-computer-use/wait_for)",
            "mcp(munim-computer-use/click)",
            "mcp(munim-computer-use/type_text)",
            "mcp(munim-computer-use/press_key)",
            "mcp(munim-computer-use/scroll)",
            "mcp(munim-computer-use/activate_app)",
            "mcp(munim-computer-use/launch_app)",
            "mcp(munim-computer-use/screenshot)",
            "mcp(munim-computer-use/list_displays)",
            "mcp(munim-computer-use/list_windows)",
            "mcp(munim-computer-use/set_window)",
            "mcp(munim-computer-use/right_click)",
            "mcp(munim-computer-use/drag)",
            "mcp(munim-computer-use/set_value)",
            "mcp(munim-computer-use/perform_action)",
            "mcp(munim-computer-use/invoke_menu)",
            "mcp(munim-computer-use/zoom)",
            "mcp(munim-computer-use/hover)",
            "mcp(munim-computer-use/point_at)",
            "mcp(munim-computer-use/wait)",
            "mcp(munim-computer-use/run_steps)",
            "mcp(munim-computer-use/select_text)",
            "mcp(munim-computer-use/clipboard_read)",
            "mcp(munim-computer-use/clipboard_write)",
        ]
        let settingsObj: [String: Any] = [
            "permissions": [
                "allow": allowedTools,
            ],
        ]
        let settingsJSON = (try? JSONSerialization.data(withJSONObject: settingsObj))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"

        var args = [
            "-p", promptText,
            "--output-format", "stream-json",
            "--model", model,
            "--no-server",
            "--settings", settingsJSON,
        ]
        if let convId = lastConversationId {
            args.append(contentsOf: ["--conversation", convId])
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: agyPath)
        proc.arguments = args
        proc.currentDirectoryURL = TinyDivePaths.workspaceURL

        var env = ProcessInfo.processInfo.environment
        let extraPath = "\(FileManager.default.homeDirectoryForCurrentUser.path)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        if let existing = env["PATH"], !existing.isEmpty {
            env["PATH"] = "\(extraPath):\(existing)"
        } else {
            env["PATH"] = extraPath
        }
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        safety.registerAgentProcess(proc)
        defer { safety.registerAgentProcess(nil) }

        do {
            try proc.run()
        } catch {
            Log.error("Failed to spawn agy at \(agyPath): \(error.localizedDescription)")
            DispatchQueue.main.async {
                onComplete(.failure(error))
            }
            return
        }

        var buffer = Data()
        var finalResponse = ""
        var streamAccumulated = ""
        var resultError: String?
        let handle = outPipe.fileHandleForReading

        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)

            while let nlIdx = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[buffer.startIndex..<nlIdx]
                buffer.removeSubrange(buffer.startIndex...nlIdx)
                guard !lineData.isEmpty,
                      let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any]
                else { continue }

                if !safety.isRunActive(runGeneration) {
                    break
                }

                let event = obj["event"] as? String ?? ""
                if event == "init", let cid = obj["conversation_id"] as? String, !cid.isEmpty {
                    self.lastConversationId = cid
                } else if event == "step_update", let su = obj["step_update"] as? [String: Any] {
                    let stepType = su["step_type"] as? String ?? ""
                    let state = su["state"] as? String ?? ""
                    if stepType == "agent_response", let delta = su["text_delta"] as? String, !delta.isEmpty {
                        streamAccumulated += delta
                        DispatchQueue.main.async {
                            guard self.safety.isRunActive(runGeneration) else { return }
                            onStreamDelta(delta)
                        }
                    } else if stepType == "tool" || stepType == "tool_call" || stepType == "mcp_tool" {
                        let rawTool = su["tool_name"] as? String ?? ""
                        var serverName = ""
                        var mcpTool = rawTool
                        if rawTool == "call_mcp_tool",
                           let info = su["tool_info"] as? [String: Any],
                           let params = info["parameters"] as? [String: Any]
                        {
                            serverName = (params["ServerName"] as? String) ?? ""
                            mcpTool = (params["ToolName"] as? String) ?? rawTool
                        }
                        if state == "DONE", let dur = su["duration_seconds"] as? Double {
                            Log.action("step_timing", detail: "server=\(serverName.isEmpty ? "builtin" : serverName) tool=\(mcpTool) ms=\(Int((dur * 1000).rounded()))")
                        }
                        if state == "ACTIVE" && !mcpTool.isEmpty && mcpTool != "read_file" && mcpTool != "show_status" && mcpTool != "show_response" {
                            let label = Self.friendlyToolStatus(mcpTool)
                            DispatchQueue.main.async {
                                guard self.safety.isRunActive(runGeneration) else { return }
                                onStatus(.acting, label)
                            }
                        }
                    }
                } else if event == "result", let res = obj["result"] as? [String: Any] {
                    if let cid = res["conversation_id"] as? String, !cid.isEmpty {
                        self.lastConversationId = cid
                    }
                    let status = res["status"] as? String ?? ""
                    if let respText = res["response"] as? String {
                        finalResponse = respText.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    if status == "ERROR" {
                        resultError = (res["error"] as? String) ?? "Antigravity returned an error."
                    }
                }
            }

            if !safety.isRunActive(runGeneration) {
                if proc.isRunning { proc.terminate() }
                break
            }
        }

        proc.waitUntilExit()
        let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if !safety.isRunActive(runGeneration) {
            Log.info("AgentBridge run \(runGeneration) ended after kill/supersede")
            return
        }

        let totalMs = Int(((CFAbsoluteTimeGetCurrent() - turnStart) * 1000).rounded())
        if let resultError {
            Log.error("AgentBridge error (\(totalMs) ms): \(resultError)")
            DispatchQueue.main.async {
                onComplete(.failure(NSError(domain: "AgentBridge", code: -1, userInfo: [NSLocalizedDescriptionKey: resultError])))
            }
            return
        }

        if proc.terminationStatus != 0 && finalResponse.isEmpty && streamAccumulated.isEmpty {
            let msg = errText.isEmpty ? "agy exited with status \(proc.terminationStatus)." : String(errText.prefix(240))
            Log.error("AgentBridge non-zero exit (\(totalMs) ms): \(msg)")
            DispatchQueue.main.async {
                onComplete(.failure(NSError(domain: "AgentBridge", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: msg])))
            }
            return
        }

        let reply = finalResponse.isEmpty ? streamAccumulated.trimmingCharacters(in: .whitespacesAndNewlines) : finalResponse
        Log.info("AgentBridge finished rc=\(proc.terminationStatus) total_ms=\(totalMs) chars=\(reply.count)")
        DispatchQueue.main.async {
            onComplete(.success(reply))
        }
    }

    private static func friendlyToolStatus(_ toolName: String) -> String {
        let lower = toolName.lowercased()
        if lower.contains("run_steps") { return "Running batched steps…" }
        if lower.contains("get_app_state") || lower.contains("accessibility_tree") { return "Reading screen elements…" }
        if lower.contains("wait_for") { return "Waiting for element…" }
        if lower.contains("invoke_menu") { return "Choosing menu item…" }
        if lower.contains("perform_action") { return "Triggering control…" }
        if lower.contains("launch_app") || lower.contains("open_app") || lower.contains("activate_app") { return "Opening app…" }
        if lower.contains("zoom") { return "Zooming into screen…" }
        if lower.contains("screenshot") { return "Checking screen…" }
        if lower.contains("applescript") { return "Running app automation…" }
        if lower.contains("double_click") { return "Double-clicking…" }
        if lower.contains("right_click") { return "Right-clicking…" }
        if lower.contains("click") { return "Clicking…" }
        if lower.contains("type_text") || lower.contains("set_value") { return "Typing…" }
        if lower.contains("press_key") { return "Pressing key…" }
        if lower.contains("scroll") { return "Scrolling…" }
        if lower.contains("clipboard") { return "Accessing clipboard…" }
        if lower.contains("wait") { return "Waiting…" }
        return "Working…"
    }

    static let systemInstructions = """
    You are TinyDive, a concise voice-first macOS floating assistant running via Antigravity.
    Two MCP servers are connected:
    1. `tinydive` (Floating Face + AppleScript + Grid Fallback):
       - show_status(state: "idle"|"listening"|"thinking"|"acting"|"done"|"error", message: string)
       - show_response(text: string, append?: bool)
       - run_applescript(script: string)  // reliable for Notes, Safari, Finder, Chrome, Music
       - screenshot(window_title?: string, app_name?: string, grid?: bool)  // set grid=true for faint 100 px coordinate grid
       - clipboard_read() / clipboard_write(text: string)
       - fallback click/double_click/right_click/type_text/press_key/scroll/open_app/wait/accessibility_tree (with mouse-takeover brake)
    2. `munim-computer-use` (PRIMARY Hands & Eyes — prefer for speed & accuracy):
       - Accessibility-first: `get_app_state` (returns element IDs!), `click` by element id, `set_value`, `perform_action`, `invoke_menu`, `wait_for`, `launch_app`, `activate_app`, `list_windows`, `list_apps`.
       - Batch multiple sequential actions into a single `run_steps` call whenever possible to minimize latency!
       - Only take `screenshot` or `zoom` when the accessibility tree is insufficient (e.g., visual web UI). If guessing pixels, `tinydive.screenshot(grid=true)` overlays a faint 100 px coordinate grid.
    Workflow:
    - For simple Q&A (math, facts), reply concisely in 1–2 sentences without touching the screen.
    - For Mac actions:
      1. Call `tinydive.show_status(state="acting", message="<short plain step>")` as you go.
      2. Prefer `tinydive.run_applescript` for Notes/Safari/Chrome URLs/Finder scripts, and `munim-computer-use` (`get_app_state`, element IDs, `run_steps`) for UI interactions — avoid unnecessary screenshots!
      3. Finish by calling `tinydive.show_response(text="<concise summary>")` and `tinydive.show_status(state="done", message="Done")`.
    Safety rules (non-negotiable):
    - Never type passwords, never approve purchases or payments, never send messages or emails, never delete files, never change system settings.
    - Before any irreversible or outward-facing action, call `tinydive.show_response` to ask the user and stop immediately to wait for their yes.
    - Never use `run_command`, `write_file`, or `edit_file` — use only `munim-computer-use` and `tinydive` MCP tools.
    """
}
