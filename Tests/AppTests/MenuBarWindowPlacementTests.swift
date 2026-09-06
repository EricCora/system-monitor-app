import AppKit
import XCTest
@testable import PulseBarApp

@MainActor
final class MenuBarWindowPlacementTests: XCTestCase {
    func testClampedFrameMovesLeftOverflowIntoVisibleFrame() {
        let visibleFrame = NSRect(x: 0, y: 0, width: 1440, height: 878)
        let frame = NSRect(x: -180, y: 100, width: 860, height: 720)

        let clamped = MenuBarWindowPlacement.clampedFrame(
            frame,
            to: visibleFrame
        )

        XCTAssertEqual(clamped, NSRect(x: 0, y: 100, width: 860, height: 720))
    }

    func testClampedFrameMovesRightAndBottomOverflowIntoNonzeroVisibleFrame() {
        let visibleFrame = NSRect(x: 1440, y: -40, width: 1600, height: 1200)
        let frame = NSRect(x: 2960, y: -100, width: 300, height: 1400)

        let clamped = MenuBarWindowPlacement.clampedFrame(
            frame,
            to: visibleFrame
        )

        XCTAssertEqual(clamped, NSRect(x: 2740, y: -40, width: 300, height: 1200))
    }

    func testClampedFrameReducesOversizedWindowAndIsIdempotent() {
        let visibleFrame = NSRect(x: -1920, y: 0, width: 1920, height: 1080)
        let oversized = NSRect(x: -2000, y: -100, width: 2200, height: 1400)

        let clamped = MenuBarWindowPlacement.clampedFrame(
            oversized,
            to: visibleFrame
        )
        let reclamped = MenuBarWindowPlacement.clampedFrame(
            clamped,
            to: visibleFrame
        )

        XCTAssertEqual(clamped, NSRect(x: -1920, y: 0, width: 1920, height: 1080))
        XCTAssertEqual(reclamped, clamped)
    }

    func testClampedFrameLeavesFrameAloneWhenVisibleFrameIsInvalid() {
        let frame = NSRect(x: -100, y: 20, width: 860, height: 720)

        XCTAssertEqual(
            MenuBarWindowPlacement.clampedFrame(
                frame,
                to: .zero
            ),
            frame
        )
    }

    func testFrameAnchorsBelowButtonAndClampsLeftOverflow() {
        let frame = MenuBarWindowPlacement.frame(
            forPanelSize: NSSize(width: 860, height: 720),
            below: NSRect(x: 10, y: 870, width: 24, height: 24),
            visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 870)
        )

        XCTAssertEqual(frame, NSRect(x: 0, y: 150, width: 860, height: 720))
    }

    func testFrameRightAlignsToStatusButtonBeforeClamping() {
        let frame = MenuBarWindowPlacement.frame(
            forPanelSize: NSSize(width: 860, height: 720),
            below: NSRect(x: 1200, y: 870, width: 24, height: 24),
            visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 870)
        )

        XCTAssertEqual(frame, NSRect(x: 364, y: 150, width: 860, height: 720))
    }

    func testFrameAnchorsToNegativeCoordinateDisplay() {
        let frame = MenuBarWindowPlacement.frame(
            forPanelSize: NSSize(width: 860, height: 720),
            below: NSRect(x: -1900, y: 1040, width: 24, height: 24),
            visibleFrame: NSRect(x: -1920, y: 0, width: 1920, height: 1080)
        )

        XCTAssertEqual(frame, NSRect(x: -1920, y: 320, width: 860, height: 720))
    }

    func testDashboardDismissalIgnoresDetachedMetricsPane() {
        let dashboardWindow = NSPanel()
        let statusWindow = NSWindow()
        let detachedPane = DetachedMetricsPanel()

        XCTAssertFalse(
            MenuBarPanelController.shouldDismissDashboard(
                for: detachedPane,
                dashboardWindow: dashboardWindow,
                statusWindow: statusWindow
            )
        )
    }

    func testDashboardDismissalAllowsClicksOutsidePulseBarWindows() {
        let dashboardWindow = NSPanel()
        let statusWindow = NSWindow()
        let outsideWindow = NSWindow()

        XCTAssertTrue(
            MenuBarPanelController.shouldDismissDashboard(
                for: outsideWindow,
                dashboardWindow: dashboardWindow,
                statusWindow: statusWindow
            )
        )
    }
}
