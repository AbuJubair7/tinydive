import SwiftUI

@MainActor
final class ShortcutCaptureModel: ObservableObject {
    @Published var isRecording = false
    @Published var preview: ShortcutSpec?
    @Published var errorMessage: String?
}

struct SettingsView: View {
    @ObservedObject var state: AppState
    @ObservedObject var capture: ShortcutCaptureModel
    let onStartCapture: () -> Void
    let onStopCapture: () -> Void
    let onSelectLanguage: (VoiceLanguage) -> Void
    let onToggleAutoHide: (Bool) -> Void
    let onToggleStartAtLogin: (Bool) -> Void
    let onSelectModel: (String) -> Void
    let onOpenAccessibility: () -> Void
    let onOpenInputMonitoring: () -> Void
    let onOpenScreenRecording: () -> Void
    let onOpenMicrophone: () -> Void
    let onOpenLog: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("TinyDive Settings")
                .font(.headline)

            GroupBox("Summon / Listen Shortcut") {
                HStack {
                    Text(capture.isRecording ? (capture.preview?.displayName ?? "Press key combination…") : state.summonShortcut.displayName)
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(capture.isRecording ? Color.accentColor : Color.primary)
                    Spacer()
                    if capture.isRecording {
                        Button("Cancel", action: onStopCapture)
                    } else {
                        Button("Record Shortcut…", action: onStartCapture)
                    }
                }
                .padding(.vertical, 2)
                if let err = capture.errorMessage {
                    Text(err).font(.caption).foregroundStyle(.red)
                }
                Text("Press to start listening immediately (press again to finish & run). Escape cancels.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            GroupBox("Voice Input (TinyDictate Offline Models)") {
                VStack(alignment: .leading, spacing: 6) {
                    Picker("Language", selection: Binding(
                        get: { state.voiceLanguage },
                        set: { onSelectLanguage($0) }
                    )) {
                        ForEach(VoiceLanguage.allCases) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }
                    .pickerStyle(.segmented)

                    Text("Reuses TinyDictate.app & models in ~/Library/Application Support/TinyDictate/models/. Spoken text stays off-screen; replies appear in a black rounded pill.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }

            GroupBox("Behavior") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Auto-hide reply bubble after a few seconds", isOn: Binding(
                        get: { state.autoHideAfterResponse },
                        set: { onToggleAutoHide($0) }
                    ))
                    Toggle("Start at Login (default off)", isOn: Binding(
                        get: { state.startAtLogin },
                        set: { onToggleStartAtLogin($0) }
                    ))

                    Picker("Antigravity Model", selection: Binding(
                        get: { state.selectedModel },
                        set: { onSelectModel($0) }
                    )) {
                        Text("Gemini Helium (Low) — fastest").tag("gemini-helium-low")
                        Text("Gemini Helium (Medium)").tag("gemini-helium-medium")
                        Text("Gemini Helium (High)").tag("gemini-helium-high")
                    }
                }
                .padding(.vertical, 2)
            }

            GroupBox("Permissions (System Settings → Privacy & Security)") {
                VStack(alignment: .leading, spacing: 6) {
                    permissionRow(name: "Accessibility (auto-listen & control)", granted: state.hasAccessibility, action: onOpenAccessibility)
                    permissionRow(name: "Input Monitoring (Esc ×2 globally)", granted: state.hasInputMonitoring, action: onOpenInputMonitoring)
                    permissionRow(name: "Screen Recording (screenshots)", granted: state.hasScreenRecording, action: onOpenScreenRecording)
                    permissionRow(name: "Microphone (silence auto-stop)", granted: state.hasMicrophone, action: onOpenMicrophone)
                }
                .padding(.vertical, 2)
            }

            HStack {
                Button("Open Action Log", action: onOpenLog)
                Spacer()
                Text("Kill switch: Esc ×2 / move mouse")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .frame(width: 450)
    }

    private func permissionRow(name: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(granted ? Color.green : Color.orange)
                .frame(width: 16)
            Text(name)
                .font(.callout)
            Spacer()
            Text(granted ? "Enabled" : "Needed")
                .font(.caption)
                .foregroundStyle(granted ? Color.green : Color.orange)
            Button("Open…", action: action)
                .controlSize(.small)
        }
    }
}
