//
//  AIAssistOverlayManager.swift
//  Syntra
//
//  Manages a single floating AI-assist chat overlay window. No dormant pill,
//  no separate shapes — just a clean window that opens, closes, and grows
//  taller when a chat is active.
//

import Cocoa
import SwiftUI
import Carbon
import Combine

final class AIAssistOverlayManager: ObservableObject {

    // MARK: - Singleton
    static let shared = AIAssistOverlayManager()

    // MARK: - Published properties
    @Published var isVisible: Bool = false
    @Published var isAnimating: Bool = false

    // MARK: - Sizing
    private let fullCompactSize = NSSize(width: 520, height: 200)
    private let fullExpandedSize = NSSize(width: 520, height: 620)
    private let windowMargin: CGFloat = 12
    private var fullSize: NSSize { isChatActive ? fullExpandedSize : fullCompactSize }
    private(set) var isChatActive: Bool = false
    private var savedFullFrame: NSRect?

    // MARK: - Private
    private var cancellables = Set<AnyCancellable>()
    private let contextManager = AIContextManager.shared

    lazy var windowViewController = AIAssistWindowController()
    deinit { NotificationCenter.default.removeObserver(self) }

    // MARK: - Reset / stop

    private func resetState() {
        let snapshot = AIConnectionManager.shared.visibleConversationSnapshot()
        if !snapshot.isEmpty {
            ChatHistoryStore.shared.save(messages: snapshot)
        }
        AIConnectionManager.shared.clearConversation()
        Task { @MainActor in
            AIConnectionManager.shared.isReceiving = false
        }
    }

    func stop() {
        windowViewController.window?.orderOut(nil)
        resetState()
        isChatActive = false
        isVisible = false
        isAnimating = false
    }

    // MARK: - Toggle / show

    func toggle() {
        guard let window = windowViewController.window else { show(); return }
        if window.isVisible {
            stop()
            return
        }
        show()
    }

    /// Global ⇧⌘1 behavior: real toggle. If Syntra is hidden, bring it to the
    /// current browser/app/Space; if it is already visible, close it.
    func toggleFromGlobalShortcut() {
        guard let window = windowViewController.window else { show(); return }
        if window.isVisible || isVisible {
            stop()
        } else {
            show(captureContext: true)
        }
    }

    /// Used by the global ⇧⌘1 shortcut. It should always bring Syntra to the
    /// current desktop/browser/app instead of hiding an already-open window.
    func summon() {
        guard let window = windowViewController.window else { show(); return }
        guard window.isVisible else { show(); return }

        configureWindowLevel(window)
        savedFullFrame = frameForSummon(window.frame)
        if let savedFullFrame, savedFullFrame != window.frame {
            window.setFrame(savedFullFrame, display: false)
        }
        window.alphaValue = 1
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        isVisible = true
    }

    /// Grow taller when a chat begins; shrink back when cleared.
    func setChatActive(_ active: Bool) {
        guard active != isChatActive else { return }
        isChatActive = active
        guard let window = windowViewController.window,
              window.isVisible else { return }
        let current = window.frame
        let targetHeight = (active ? fullExpandedSize : fullCompactSize).height
        var target = current
        target.size.height = targetHeight
        target = clampKeepingBottomLeft(target)
        // Keep the user's chosen bottom-left position fixed. The panel should
        // spring open upward from where it already is, never jump around screen.
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.46
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.18, 0.94, 0.18, 1.0)
            window.animator().setFrame(target, display: true)
        }, completionHandler: { [weak self] in
            self?.savedFullFrame = target
        })
    }

    func show(captureContext: Bool = true) {
        guard !isAnimating, let window = windowViewController.window else { return }

        let mousePoint = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mousePoint, $0.frame, false) } ?? NSScreen.main
        var target = savedFullFrame ?? defaultFullFrame(near: mousePoint, on: screen)
        target.size = fullSize
        savedFullFrame = target

        // No window-position animation: opening should not shove the app around.
        window.setFrame(target, display: false)
        window.alphaValue = 0
        configureWindowLevel(window)
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        isAnimating = true
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.20, 0.86, 0.22, 1.0)
            window.animator().alphaValue = 1
        }, completionHandler: { [weak self] in
            guard let self else { return }
            self.isAnimating = false
            guard self.isVisible, window.isVisible else { return }
            self.summon()
        })

        isVisible = true

        if captureContext {
            Task {
                try await contextManager.captureCurrentContext(captureImage: true)
            }
        }
    }

    // MARK: - Helpers

    private func configureWindowLevel(_ window: NSWindow) {
        window.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.hidesOnDeactivate = false
        window.canHide = false
    }

    func refreshScreenContextAndSummon() {
        summon()
        Task { try? await contextManager.captureCurrentContext(captureImage: true) }
    }

    private func defaultFullFrame(near point: NSPoint, on screen: NSScreen?) -> NSRect {
        let s = screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var frame = NSRect(origin: .zero, size: fullSize)
        frame.origin.x = min(max(point.x - fullSize.width / 2, s.minX + 12), s.maxX - fullSize.width - 12)
        frame.origin.y = min(max(point.y - fullSize.height + 40, s.minY + 12), s.maxY - fullSize.height - 12)
        return frame
    }

    private func clampToScreen(_ frame: NSRect, around point: NSPoint) -> NSRect {
        let s = (NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) } ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var f = frame
        f.origin.x = min(max(f.origin.x, s.minX + 8), s.maxX - f.width - 8)
        f.origin.y = min(max(f.origin.y, s.minY + 8), s.maxY - f.height - 8)
        return f
    }

    private func clampToVisibleScreenIfNeeded(_ frame: NSRect) -> NSRect {
        if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }) { return frame }
        return clampToScreen(frame, around: NSEvent.mouseLocation)
    }

    private func frameForSummon(_ frame: NSRect) -> NSRect {
        if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }) {
            return clampKeepingBottomLeft(frame)
        }
        let mousePoint = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mousePoint, $0.frame, false) } ?? NSScreen.main
        var target = defaultFullFrame(near: mousePoint, on: screen)
        target.size = fullSize
        return target
    }

    private func clampKeepingBottomLeft(_ frame: NSRect) -> NSRect {
        let screen = NSScreen.screens.first { $0.visibleFrame.intersects(frame) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var f = frame
        f.origin.x = min(max(f.origin.x, visible.minX + windowMargin), visible.maxX - f.width - windowMargin)
        f.origin.y = min(max(f.origin.y, visible.minY + windowMargin), visible.maxY - f.height - windowMargin)
        return f
    }

    // MARK: - Screenshot helpers

    func captureScreenshot() {
        Task {
            let window = windowViewController.window
            await MainActor.run {
                if !(window?.isVisible ?? false) {
                    self.show()
                }
            }
            try? await Task.sleep(nanoseconds: 200_000_000)

            if let data = await ScreenshotCapture.captureHidingWindow(window, mode: .interactive) {
                await MainActor.run {
                    AIConnectionManager.shared.pendingImages.append(data)
                }
            }
        }
    }
}
