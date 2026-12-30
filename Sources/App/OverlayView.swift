import SwiftUI

enum OrbMenuAction {
    case listen
    case stop
    case language(VoiceLanguage)
    case toggleAutoHide
    case openSettings
    case openLog
    case hide
    case quit
}

private struct OverlaySizeKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next.width > 0 && next.height > 0 {
            value = next
        }
    }
}

/// Pure transparent floating canvas showing ONLY:
/// - Upper-middle circular SkyDive-style logo orb (idle / listening / thinking / acting)
/// - Snug rounded black bubble with pure white font for replies & brief step text (never dictated text)
struct OverlayView: View {
    @ObservedObject var state: AppState
    let onOrbClick: () -> Void
    let onBubbleClick: () -> Void
    let onMenuAction: (OrbMenuAction) -> Void
    let onContentSizeChange: (CGSize) -> Void

    @FocusState private var catcherFocused: Bool
    @State private var pulse = false
    @State private var spinAngle: Double = 0
    @State private var hoverOrb = false

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                // Hidden 1×1 text catcher inside the same window so TinyDictate never types
                // spoken words onto the user's screen or into another app while TinyDive listens.
                TextField("", text: $state.hiddenCatcherText)
                    .textFieldStyle(.plain)
                    .focused($catcherFocused)
                    .frame(width: 1, height: 1)
                    .opacity(0.001)
                    .allowsHitTesting(false)

                orbLogo
            }

            if let text = state.bubbleText, !text.isEmpty {
                replyBubble(text: text)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 22) // transparent breathing room strictly for soft drop shadows
        .background(Color.clear)
        .animation(.easeOut(duration: 0.14), value: state.bubbleText)
        .onReceive(NotificationCenter.default.publisher(for: .tinyDiveFocusCatcher)) { _ in
            catcherFocused = true
        }
    }

    // MARK: - Upper-Middle Floating Logo Orb

    private var orbLogo: some View {
        ZStack {
            // Soft outer pulse ring while actively listening
            if state.statusKind == .listening {
                Circle()
                    .stroke(Color.white.opacity(0.45), lineWidth: 1.5)
                    .frame(width: 48, height: 48)
                    .scaleEffect(pulse ? 1.38 : 1.02)
                    .opacity(pulse ? 0.0 : 0.65)
            }

            // Solid black circular badge (no square frame anywhere)
            Circle()
                .fill(Color.black.opacity(0.95))
                .frame(width: 48, height: 48)
                .shadow(color: Color.black.opacity(0.38), radius: 10, x: 0, y: 4)

            // Crisp hairline rim border
            Circle()
                .stroke(rimColor, lineWidth: state.statusKind == .listening ? 1.4 : 1.0)
                .frame(width: 48, height: 48)

            // Rotating white working arc while thinking or acting on screen
            if state.statusKind == .thinking || state.statusKind == .acting {
                Circle()
                    .trim(from: 0.0, to: 0.28)
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                    .frame(width: 48, height: 48)
                    .rotationEffect(.degrees(spinAngle))
            }

            // Center emblem
            orbEmblem
        }
        .frame(width: 64, height: 64)
        .contentShape(Circle())
        .scaleEffect(hoverOrb ? 1.05 : 1.0)
        .animation(.easeOut(duration: 0.12), value: hoverOrb)
        .onHover { hoverOrb = $0 }
        .onTapGesture { onOrbClick() }
        .contextMenu {
            Button(state.isListening ? "Stop Listening & Run" : "Listen Now (\(state.summonShortcut.compactSymbols))") {
                onMenuAction(.listen)
            }
            if state.isBusy {
                Button("Stop Current Task (Esc ×2)") {
                    onMenuAction(.stop)
                }
            }
            Divider()
            Menu("Voice Language") {
                ForEach(VoiceLanguage.allCases) { lang in
                    Button {
                        onMenuAction(.language(lang))
                    } label: {
                        Text(state.voiceLanguage == lang ? "✓ \(lang.displayName)" : lang.displayName)
                    }
                }
            }
            Button(state.autoHideAfterResponse ? "✓ Auto-Hide Replies" : "Auto-Hide Replies") {
                onMenuAction(.toggleAutoHide)
            }
            Divider()
            Button("Settings…") { onMenuAction(.openSettings) }
            Button("Open Action Log…") { onMenuAction(.openLog) }
            Button("Hide Floating Icon") { onMenuAction(.hide) }
            Divider()
            Button("Quit TinyDive") { onMenuAction(.quit) }
        }
        .onAppear { startAnimationsIfNeeded() }
        .onChange(of: state.statusKind) { _ in startAnimationsIfNeeded() }
        .help(orbTooltip)
    }

    @ViewBuilder
    private var orbEmblem: some View {
        switch state.statusKind {
        case .listening:
            HStack(spacing: 3.5) {
                ForEach(0..<4, id: \.self) { i in
                    let base: [CGFloat] = [10, 18, 15, 9]
                    let amp = CGFloat(max(0.22, min(1.0, state.audioLevel * 1.4)))
                    let pulseScale: CGFloat = pulse ? [1.25, 0.72, 1.18, 0.85][i] : [0.78, 1.22, 0.82, 1.2][i]
                    Capsule(style: .continuous)
                        .fill(Color.white)
                        .frame(width: 3.0, height: max(5, min(24, base[i] * max(pulseScale * 0.8, amp * 1.35))))
                }
            }
            .animation(.easeInOut(duration: 0.16), value: state.audioLevel)
        case .thinking, .acting:
            // Minimal geometric dive-pulse dot while working
            Circle()
                .fill(Color.white)
                .frame(width: 10, height: 10)
                .scaleEffect(pulse ? 1.18 : 0.82)
        case .error:
            Image(systemName: "exclamationmark")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(Color.white)
        case .stopped:
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(Color.white)
                .frame(width: 11, height: 11)
        default:
            // Clean minimalist SkyDive-inspired chevron/wave glyph (pure white on black)
            SkyDiveGlyph()
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                .frame(width: 22, height: 18)
        }
    }

    private var rimColor: Color {
        switch state.statusKind {
        case .listening: return Color.white.opacity(0.65)
        case .done: return Color.white.opacity(0.38)
        case .error: return Color.red.opacity(0.75)
        case .stopped: return Color.orange.opacity(0.65)
        default: return Color.white.opacity(0.22)
        }
    }

    private var orbTooltip: String {
        switch state.statusKind {
        case .listening: return "Listening… click or press \(state.summonShortcut.compactSymbols) to finish"
        case .thinking, .acting: return "\(state.statusMessage) — click or press Esc ×2 to stop"
        default: return "TinyDive — click or press \(state.summonShortcut.compactSymbols) to speak"
        }
    }

    private func startAnimationsIfNeeded() {
        if state.statusKind == .listening || state.statusKind == .thinking || state.statusKind == .acting {
            withAnimation(.easeInOut(duration: 0.78).repeatForever(autoreverses: true)) {
                pulse = true
            }
        } else {
            withAnimation(.easeOut(duration: 0.15)) {
                pulse = false
            }
        }
        if state.statusKind == .thinking || state.statusKind == .acting {
            spinAngle = 0
            withAnimation(.linear(duration: 1.05).repeatForever(autoreverses: false)) {
                spinAngle = 360
            }
        }
    }

    // MARK: - Snug White-on-Black Rounded Reply Bubble (only wraps the font area)

    private func replyBubble(text: String) -> some View {
        let metrics = BubbleMetrics.measure(text: text, isStatusOnly: state.bubbleIsStatusOnly)
        return Text(text)
            .font(.system(size: metrics.fontSize, weight: state.bubbleIsStatusOnly ? .medium : .regular))
            .foregroundStyle(Color.white)
            .lineLimit(nil)
            .multilineTextAlignment(metrics.isShort ? .center : .leading)
            .lineSpacing(metrics.lineSpacing)
            .padding(.horizontal, metrics.hPad)
            .padding(.vertical, metrics.vPad)
            .frame(width: metrics.bubbleSize.width, height: metrics.bubbleSize.height, alignment: metrics.isShort ? .center : .leading)
            .background(
                RoundedRectangle(cornerRadius: metrics.isShort ? 16 : 14, style: .continuous)
                    .fill(Color.black.opacity(0.95))
            )
            .overlay(
                RoundedRectangle(cornerRadius: metrics.isShort ? 16 : 14, style: .continuous)
                    .stroke(state.bubbleIsError ? Color.red.opacity(0.65) : Color.white.opacity(0.18), lineWidth: 1.0)
            )
            .shadow(color: Color.black.opacity(0.36), radius: 12, x: 0, y: 5)
            .onTapGesture { onBubbleClick() }
    }
}

enum BubbleMetrics {
    static let orbFrameSize: CGFloat = 64
    static let topPad: CGFloat = 14
    static let bottomPad: CGFloat = 22
    static let sidePad: CGFloat = 18
    static let gapBetweenOrbAndBubble: CGFloat = 10
    static let maxTextWidth: CGFloat = 368

    struct Result {
        let isShort: Bool
        let fontSize: CGFloat
        let lineSpacing: CGFloat
        let hPad: CGFloat
        let vPad: CGFloat
        let bubbleSize: CGSize
        let totalWindowSize: CGSize
    }

    static func measure(text: String?, isStatusOnly: Bool) -> Result {
        let minW = orbFrameSize + sidePad * 2
        let minH = topPad + orbFrameSize + bottomPad
        guard let text, !text.isEmpty else {
            return Result(
                isShort: true, fontSize: 13.5, lineSpacing: 2.5, hPad: 14, vPad: 8,
                bubbleSize: .zero, totalWindowSize: CGSize(width: minW, height: minH)
            )
        }
        let isShort = text.count <= 44 && !text.contains("\n")
        let fontSize: CGFloat = isStatusOnly ? 12.5 : 13.5
        let weight: NSFont.Weight = isStatusOnly ? .medium : .regular
        let lineSpacing: CGFloat = 2.5
        let hPad: CGFloat = isShort ? 14 : 16
        let vPad: CGFloat = isShort ? 8 : 11

        let font = NSFont.systemFont(ofSize: fontSize, weight: weight)
        let para = NSMutableParagraphStyle()
        para.lineSpacing = lineSpacing
        para.lineBreakMode = .byWordWrapping
        para.alignment = isShort ? .center : .left

        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .paragraphStyle: para,
        ]
        let constraint = CGSize(width: maxTextWidth, height: .greatestFiniteMagnitude)
        let rect = (text as NSString).boundingRect(
            with: constraint,
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attrs,
            context: nil
        )
        // Small safety buffer (+6w, +6h) so SwiftUI glyph rounding never clips bottom descenders or last word.
        let bw = ceil(min(maxTextWidth, max(16, rect.width))) + hPad * 2 + 6
        let bh = ceil(max(font.capHeight, rect.height)) + vPad * 2 + 6
        let totalW = max(minW, ceil(bw) + sidePad * 2)
        let totalH = topPad + orbFrameSize + gapBetweenOrbAndBubble + ceil(bh) + bottomPad
        return Result(
            isShort: isShort,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            hPad: hPad,
            vPad: vPad,
            bubbleSize: CGSize(width: ceil(bw), height: ceil(bh)),
            totalWindowSize: CGSize(width: totalW, height: totalH)
        )
    }
}

/// Minimal geometric mark for the floating logo orb.
private struct SkyDiveGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let w = rect.width
        let h = rect.height
        // Top arc
        p.move(to: CGPoint(x: w * 0.14, y: h * 0.36))
        p.addQuadCurve(to: CGPoint(x: w * 0.86, y: h * 0.36), control: CGPoint(x: w * 0.5, y: h * 0.0))
        // Lower crisp dive chevron
        p.move(to: CGPoint(x: w * 0.24, y: h * 0.62))
        p.addLine(to: CGPoint(x: w * 0.5, y: h * 0.88))
        p.addLine(to: CGPoint(x: w * 0.76, y: h * 0.62))
        return p
    }
}

extension Notification.Name {
    static let tinyDiveFocusCatcher = Notification.Name("com.tinydive.focusCatcher")
}
