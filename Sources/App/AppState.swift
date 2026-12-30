import AppKit
import Combine
import Foundation
import ServiceManagement

struct ExchangeItem: Identifiable, Equatable {
    let id = UUID()
    let timestamp: Date
    let prompt: String
    var response: String
    var isError: Bool
}

@MainActor
final class AppState: ObservableObject {
    @Published var statusKind: AssistantStatusKind = .idle
    @Published var statusMessage: String = "Ready"
    /// Only the reply/status text shown in the tight white-on-black rounded pill.
    /// Dictated voice input is NEVER shown here.
    @Published var bubbleText: String? = nil
    @Published var bubbleIsError: Bool = false
    @Published var bubbleIsStatusOnly: Bool = false
    @Published var audioLevel: Float = 0.0
    @Published var isListening: Bool = false
    /// Hidden catcher text buffer (opacity 0.001) so TinyDictate never types into other apps while listening.
    @Published var hiddenCatcherText: String = ""
    @Published var history: [ExchangeItem] = []

    // Preferences (persisted in UserDefaults)
    @Published var summonShortcut: ShortcutSpec = .optionSpace
    @Published var voiceLanguage: VoiceLanguage = .english
    @Published var autoHideAfterResponse: Bool = true
    @Published var startAtLogin: Bool = false
    @Published var selectedModel: String = "gemini-helium-low"

    // Permissions snapshot
    @Published var hasAccessibility: Bool = false
    @Published var hasInputMonitoring: Bool = false
    @Published var hasScreenRecording: Bool = false
    @Published var hasMicrophone: Bool = false
    @Published var tinyDictateAvailable: Bool = false
    @Published var tinyDictateShortcutLabel: String = "Hold Left Control"

    var isBusy: Bool {
        statusKind == .thinking || statusKind == .acting || statusKind == .listening
    }

    func showStatusBubble(_ text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        bubbleText = clean
        bubbleIsError = false
        bubbleIsStatusOnly = true
    }

    func showReplyBubble(_ text: String, append: Bool = false, isError: Bool = false) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if append, let existing = bubbleText, !existing.isEmpty, !bubbleIsStatusOnly {
            bubbleText = existing + "\n" + clean
        } else {
            bubbleText = clean
        }
        bubbleIsError = isError
        bubbleIsStatusOnly = false
    }

    func clearBubble() {
        bubbleText = nil
        bubbleIsError = false
        bubbleIsStatusOnly = false
    }

    func recordHistory(prompt: String, response: String, isError: Bool) {
        let item = ExchangeItem(timestamp: Date(), prompt: prompt, response: response, isError: isError)
        history.append(item)
        if history.count > 10 {
            history.removeFirst(history.count - 10)
        }
    }

    func updateLastHistoryResponse(_ response: String, isError: Bool = false) {
        guard !history.isEmpty else { return }
        history[history.count - 1].response = response
        history[history.count - 1].isError = isError
    }
}

enum AppPreferences {
    private static let defaults = UserDefaults.standard
    private static let keyShortcut = "summonShortcut"
    private static let keyLanguage = "voiceLanguage"
    private static let keyAutoHide = "autoHideAfterResponse"
    private static let keyModel = "selectedModel"
    private static let keyAnchorX = "orbAnchorMidX"
    private static let keyAnchorY = "orbAnchorTopY"
    private static let keyHasPosition = "orbHasPosition"

    @MainActor
    static func load(into state: AppState) {
        if let data = defaults.data(forKey: keyShortcut),
           let spec = try? JSONDecoder().decode(ShortcutSpec.self, from: data)
        {
            state.summonShortcut = spec
        } else {
            state.summonShortcut = .optionSpace
        }
        if let rawLang = defaults.string(forKey: keyLanguage),
           let lang = VoiceLanguage(rawValue: rawLang)
        {
            state.voiceLanguage = lang
        }
        state.autoHideAfterResponse = (defaults.object(forKey: keyAutoHide) as? Bool) ?? true
        if let model = defaults.string(forKey: keyModel), !model.isEmpty {
            state.selectedModel = model
        }
        if #available(macOS 13.0, *) {
            state.startAtLogin = (SMAppService.mainApp.status == .enabled)
        } else {
            state.startAtLogin = false
        }
    }

    static func saveShortcut(_ spec: ShortcutSpec) {
        if let data = try? JSONEncoder().encode(spec) {
            defaults.set(data, forKey: keyShortcut)
        }
    }

    static func saveLanguage(_ lang: VoiceLanguage) {
        defaults.set(lang.rawValue, forKey: keyLanguage)
    }

    static func saveAutoHide(_ value: Bool) {
        defaults.set(value, forKey: keyAutoHide)
    }

    static func saveModel(_ model: String) {
        defaults.set(model, forKey: keyModel)
    }

    static func setStartAtLogin(_ enabled: Bool) -> Bool {
        if #available(macOS 13.0, *) {
            do {
                if enabled {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
                return SMAppService.mainApp.status == .enabled
            } catch {
                Log.error("SMAppService startAtLogin(\(enabled)) failed: \(error.localizedDescription)")
                return SMAppService.mainApp.status == .enabled
            }
        }
        return false
    }

    static func saveOrbAnchor(midX: CGFloat, topY: CGFloat) {
        defaults.set(true, forKey: keyHasPosition)
        defaults.set(Double(midX), forKey: keyAnchorX)
        defaults.set(Double(topY), forKey: keyAnchorY)
    }

    static func loadOrbAnchor() -> NSPoint? {
        guard defaults.bool(forKey: keyHasPosition) else { return nil }
        return NSPoint(x: defaults.double(forKey: keyAnchorX), y: defaults.double(forKey: keyAnchorY))
    }
}
