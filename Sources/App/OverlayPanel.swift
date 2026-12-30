import AppKit
import Combine
import SwiftUI

final class FloatingOrbPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Manages the completely transparent, borderless floating window holding ONLY:
/// 1. The upper-middle circular SkyDive-style logo orb (shows listening/working state)
/// 2. The snug white-on-black rounded reply bubble below it (no square container background)
/// Plus a 1×1 invisible text catcher active only while TinyDictate listens so dictation never
/// leaks into other apps or appears on screen.
@MainActor
final class OverlayPanelController: NSObject, NSWindowDelegate {
    let state: AppState
    private(set) var panel: FloatingOrbPanel?
    private var hosting: NSHostingView<OverlayView>?
    private var cancellables = Set<AnyCancellable>()
    private var isResizingProgrammatically = false
    private var anchorMidX: CGFloat = 0
    private var anchorTopY: CGFloat = 0
    private var hasAnchor = false

    var onOrbClick: (() -> Void)?
    var onBubbleClick: (() -> Void)?
    var onMenuAction: ((OrbMenuAction) -> Void)?

    var isVisible: Bool { panel?.isVisible ?? false }

    init(state: AppState) {
        self.state = state
        super.init()
    }

    func ensurePanel() {
        if panel != nil { return }

        let p = FloatingOrbPanel(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 100),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.becomesKeyOnlyIfNeeded = false
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false // SwiftUI draws tight shadows strictly on the orb & rounded reply bubble
        p.hidesOnDeactivate = false
        p.isMovableByWindowBackground = true
        p.delegate = self

        let view = OverlayView(
            state: state,
            onOrbClick: { [weak self] in self?.onOrbClick?() },
            onBubbleClick: { [weak self] in self?.onBubbleClick?() },
            onMenuAction: { [weak self] action in self?.onMenuAction?(action) },
            onContentSizeChange: { [weak self] size in self?.applyContentSize(size) }
        )
        let host = NSHostingView(rootView: view)
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        p.contentView = host
        self.hosting = host
        self.panel = p

        initAnchor()
        resizeToFitContent(display: true)

        // Secondary resize passes ensure wrapped multi-line Text never clips vertically.
        Publishers.CombineLatest(state.$bubbleText, state.$isListening)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _ in
                self?.resizeToFitContent(display: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    self?.resizeToFitContent(display: true)
                }
            }
            .store(in: &cancellables)
    }

    func showPassive() {
        ensurePanel()
        guard let p = panel else { return }
        resizeToFitContent(display: true)
        p.orderFrontRegardless()
    }

    /// Briefly focuses the transparent window's hidden 1×1 text catcher so TinyDictate inserts
    /// invisibly into TinyDive rather than typing into the user's open browser/editor.
    func focusHiddenCatcher() {
        ensurePanel()
        guard let p = panel else { return }
        p.orderFrontRegardless()
        NSRunningApplication.current.activate(options: [.activateIgnoringOtherApps])
        p.makeKeyAndOrderFront(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak p] in
            p?.makeKey()
            NotificationCenter.default.post(name: .tinyDiveFocusCatcher, object: nil)
        }
    }

    func hide() {
        panel?.orderOut(nil)
    }

    func applyContentSize(_ measured: CGSize) {
        guard let p = panel else { return }
        let w = max(96, ceil(measured.width))
        let h = max(96, ceil(measured.height))
        let x = round(anchorMidX - w / 2.0)
        let y = round(anchorTopY - h)
        let target = NSRect(x: x, y: y, width: w, height: h)
        if abs(p.frame.width - w) < 0.5 && abs(p.frame.height - h) < 0.5 && abs(p.frame.origin.y - y) < 0.5 {
            return
        }
        isResizingProgrammatically = true
        p.setFrame(target, display: true)
        isResizingProgrammatically = false
    }

    func resizeToFitContent(display: Bool) {
        guard let p = panel else { return }
        let metrics = BubbleMetrics.measure(text: state.bubbleText, isStatusOnly: state.bubbleIsStatusOnly)
        let size = metrics.totalWindowSize
        let x = round(anchorMidX - size.width / 2.0)
        let y = round(anchorTopY - size.height)

        isResizingProgrammatically = true
        p.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: display)
        isResizingProgrammatically = false
    }

    func windowDidMove(_ notification: Notification) {
        guard !isResizingProgrammatically, let p = panel else { return }
        anchorMidX = p.frame.midX
        anchorTopY = p.frame.maxY
        hasAnchor = true
        AppPreferences.saveOrbAnchor(midX: anchorMidX, topY: anchorTopY)
    }

    private func initAnchor() {
        let screens = NSScreen.screens
        if let saved = AppPreferences.loadOrbAnchor(),
           screens.contains(where: { $0.visibleFrame.contains(NSPoint(x: saved.x, y: saved.y - 24)) })
        {
            anchorMidX = saved.x
            anchorTopY = saved.y
            hasAnchor = true
            return
        }
        let mouse = NSEvent.mouseLocation
        let screen = screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main ?? screens.first
        guard let vf = screen?.visibleFrame else {
            anchorMidX = 720
            anchorTopY = 820
            hasAnchor = true
            return
        }
        // Upper-middle position right below the menu bar (SkyDive-style).
        anchorMidX = round(vf.midX)
        anchorTopY = round(vf.maxY - 12.0)
        hasAnchor = true
    }
}
