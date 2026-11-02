import AppKit
import Combine
import SwiftUI

/// Geometry helpers used by the AppKit-owned menu-bar dashboard panel.
enum MenuBarWindowPlacement {
    /// Returns a frame fully contained in `visibleFrame` whenever the visible
    /// frame has positive dimensions. Oversized panels are reduced to the
    /// visible bounds before their origin is clamped.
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

    /// Places a panel below the status item with its right edge aligned to the
    /// item, then keeps it inside the display's usable frame.
    static func frame(
        forPanelSize panelSize: NSSize,
        below statusButtonFrame: NSRect,
        visibleFrame: NSRect
    ) -> NSRect {
        clampedFrame(
            NSRect(
                x: statusButtonFrame.maxX - panelSize.width,
                y: statusButtonFrame.minY - panelSize.height,
                width: panelSize.width,
                height: panelSize.height
            ),
            to: visibleFrame
        )
    }
}

@MainActor
final class PulseBarApplicationDelegate: NSObject, NSApplicationDelegate {
    let coordinator: AppCoordinator
    private var menuBarController: MenuBarPanelController?

    override init() {
        coordinator = AppCoordinator()
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        menuBarController = MenuBarPanelController(coordinator: coordinator)
    }

    func applicationWillTerminate(_ notification: Notification) {
        menuBarController?.shutdown()
        menuBarController = nil
    }
}

@MainActor
final class MenuBarPanelController: NSObject {
    private let coordinator: AppCoordinator
    private let statusItem: NSStatusItem
    private let statusView: StatusItemHostingView
    private(set) var panel: NSPanel?
    private var cancellables = Set<AnyCancellable>()
    private var localEventMonitor: Any?
    private var globalEventMonitor: Any?
    private var activationObserver: NSObjectProtocol?

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusView = StatusItemHostingView(
            rootView: MenuBarSummaryView(coordinator: coordinator)
        )
        super.init()

        configureStatusItem()
        observeCoordinatorChanges()
    }

    func shutdown() {
        if let localEventMonitor {
            NSEvent.removeMonitor(localEventMonitor)
            self.localEventMonitor = nil
        }
        if let globalEventMonitor {
            NSEvent.removeMonitor(globalEventMonitor)
            self.globalEventMonitor = nil
        }
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
            self.activationObserver = nil
        }
        hideDashboard()
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    private func configureStatusItem() {
        guard let button = statusItem.button else { return }

        button.target = self
        button.action = #selector(toggleDashboard)
        button.toolTip = "PulseBar"
        button.setAccessibilityLabel("PulseBar")

        statusView.autoresizingMask = [.height]
        statusView.hitTestPassthrough = true
        button.addSubview(statusView)
        updateStatusItemLayout()

        localEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            guard let self, let panel = self.panel, panel.isVisible else {
                return event
            }

            let statusWindow = self.statusItem.button?.window
            if Self.shouldDismissDashboard(
                for: event.window,
                dashboardWindow: panel,
                statusWindow: statusWindow
            ) {
                Task { @MainActor in
                    self.hideDashboard()
                }
            }
            return event
        }

        globalEventMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            Task { @MainActor in
                self?.hideDashboard()
            }
        }

        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard
                let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                application.processIdentifier != NSRunningApplication.current.processIdentifier
            else {
                return
            }

            Task { @MainActor in
                self?.hideDashboard()
            }
        }

    }

    static func shouldDismissDashboard(
        for eventWindow: NSWindow?,
        dashboardWindow: NSWindow?,
        statusWindow: NSWindow?
    ) -> Bool {
        guard let eventWindow else { return false }
        if eventWindow === dashboardWindow || eventWindow === statusWindow {
            return false
        }
        return !(eventWindow is DetachedMetricsPanel)
    }

    private func observeCoordinatorChanges() {
        coordinator.objectWillChange
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    self?.updateStatusItemLayout()
                }
            }
            .store(in: &cancellables)
    }

    private func updateStatusItemLayout() {
        guard let button = statusItem.button else { return }

        statusView.layoutSubtreeIfNeeded()
        let fittingWidth = max(statusView.fittingSize.width, 18)
        statusItem.length = ceil(fittingWidth + 8)
        statusView.frame = button.bounds.insetBy(dx: 4, dy: 0)
    }

    @objc private func toggleDashboard() {
        if panel?.isVisible == true {
            hideDashboard()
        } else {
            showDashboard()
        }
    }

    func showDashboard() {
        ensurePanel()
        guard let panel, let button = statusItem.button else { return }

        let panelSize = NSSize(width: 860, height: 720)
        panel.setContentSize(panelSize)

        guard let statusButtonFrame = screenFrame(for: button) else {
            panel.center()
            panel.orderFrontRegardless()
            panel.makeKey()
            return
        }

        let screen = button.window?.screen
            ?? NSScreen.screens.first(where: { $0.frame.contains(statusButtonFrame.midPoint) })
            ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        panel.setFrame(
            MenuBarWindowPlacement.frame(
                forPanelSize: panelSize,
                below: statusButtonFrame,
                visibleFrame: visibleFrame
            ),
            display: false
        )
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    func hideDashboard() {
        guard let panel else { return }
        panel.orderOut(nil)
        panel.contentViewController = nil
        self.panel = nil
    }

    var isDashboardContentPresented: Bool { panel != nil }

    private func ensurePanel() {
        guard panel == nil else { return }

        let dashboard = DashboardView(
            coordinator: coordinator,
            statusStore: coordinator.dashboardStatusStore
        )
        let hostingController = NSHostingController(rootView: AnyView(
            dashboard
                .frame(minWidth: 860, minHeight: 720)
        ))
        let panel = PulseBarDashboardPanel(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 720),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.contentViewController = hostingController
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.moveToActiveSpace, .transient]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true

        self.panel = panel
    }

    private func screenFrame(for button: NSStatusBarButton) -> NSRect? {
        guard let window = button.window else { return nil }
        let windowFrame = button.convert(button.bounds, to: nil)
        return window.convertToScreen(windowFrame)
    }
}

@MainActor
private final class PulseBarDashboardPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class StatusItemHostingView: NSHostingView<MenuBarSummaryView> {
    var hitTestPassthrough = false

    override func hitTest(_ point: NSPoint) -> NSView? {
        hitTestPassthrough ? nil : super.hitTest(point)
    }
}

private extension NSRect {
    var midPoint: NSPoint { NSPoint(x: midX, y: midY) }
}
