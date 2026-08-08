import AppKit
import SwiftUI

/// Keeps the window-backed menu-bar dashboard inside the screen that hosts it.
///
/// `MenuBarExtra` positions a window relative to its status item, but a wide
/// dashboard can extend beyond a screen edge when the item is moved. This
/// resolver owns only the edge correction; SwiftUI remains responsible for
/// creating, sizing, and dismissing the window.
struct MenuBarWindowPlacementAccessor: NSViewRepresentable {
    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> PlacementView {
        let view = PlacementView()
        view.onWindowChange = { [weak coordinator = context.coordinator] window in
            coordinator?.resolve(window)
        }

        context.coordinator.resolve(view.window)
        DispatchQueue.main.async { [weak coordinator = context.coordinator, weak view] in
            coordinator?.resolve(view?.window)
        }
        return view
    }

    func updateNSView(_ nsView: PlacementView, context: Context) {
        context.coordinator.resolve(nsView.window)
    }

    static func dismantleNSView(_ nsView: PlacementView, coordinator: Coordinator) {
        nsView.onWindowChange = nil
        coordinator.stop()
    }

    final class PlacementView: NSView {
        var onWindowChange: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?(window)
        }
    }

    final class Coordinator {
        private weak var window: NSWindow?
        private var notificationTokens: [NSObjectProtocol] = []
        private var placementScheduled = false

        func resolve(_ window: NSWindow?) {
            guard let window else { return }

            if self.window !== window {
                stopObserving()
                self.window = window
                observe(window)
            }

            schedulePlacement()
        }

        func stop() {
            stopObserving()
            window = nil
            placementScheduled = false
        }

        private func observe(_ window: NSWindow) {
            let notificationNames: [Notification.Name] = [
                NSWindow.didBecomeKeyNotification,
                NSWindow.didChangeScreenNotification,
                NSWindow.didMoveNotification,
                NSWindow.didResizeNotification
            ]

            notificationTokens = notificationNames.map { name in
                NotificationCenter.default.addObserver(
                    forName: name,
                    object: window,
                    queue: .main
                ) { [weak self] _ in
                    self?.schedulePlacement()
                }
            }
        }

        private func stopObserving() {
            notificationTokens.forEach(NotificationCenter.default.removeObserver)
            notificationTokens.removeAll()
        }

        private func schedulePlacement() {
            guard !placementScheduled else { return }
            placementScheduled = true

            // Let MenuBarExtra finish its own open/reposition pass first. The
            // move notification can arrive before the final frame is settled.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                placementScheduled = false
                applyPlacement()
            }
        }

        private func applyPlacement() {
            guard let window else { return }
            let screen = Self.screen(for: window)
            let visibleFrame = screen?.visibleFrame
                ?? NSScreen.main?.visibleFrame
            guard let visibleFrame else { return }

            let correctedFrame = Self.clampedFrame(window.frame, to: visibleFrame)
            guard correctedFrame != window.frame else { return }
            window.setFrame(correctedFrame, display: false)
        }

        static func screen(for window: NSWindow) -> NSScreen? {
            if let screen = window.screen {
                return screen
            }

            let frame = window.frame
            let intersectingScreens = NSScreen.screens.compactMap { screen -> (NSScreen, CGFloat)? in
                let intersection = screen.visibleFrame.intersection(frame)
                guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else {
                    return nil
                }
                return (screen, intersection.width * intersection.height)
            }

            return intersectingScreens.max { lhs, rhs in lhs.1 < rhs.1 }?.0 ?? NSScreen.main
        }

        /// Returns a frame fully contained in `visibleFrame` whenever the
        /// visible frame has positive dimensions. An oversized window is
        /// reduced to the visible bounds; the dashboard's scrollable content
        /// can then adapt to the constrained window.
        static func clampedFrame(_ frame: NSRect, to visibleFrame: NSRect) -> NSRect {
            guard visibleFrame.width > 0, visibleFrame.height > 0 else { return frame }

            var result = frame
            result.size.width = min(max(frame.width, 0), visibleFrame.width)
            result.size.height = min(max(frame.height, 0), visibleFrame.height)
            result.origin.x = min(
                max(frame.origin.x, visibleFrame.minX),
                visibleFrame.maxX - result.width
            )
            result.origin.y = min(
                max(frame.origin.y, visibleFrame.minY),
                visibleFrame.maxY - result.height
            )
            return result
        }
    }
}
