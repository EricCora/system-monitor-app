import AppKit
import XCTest
@testable import PulseBarApp

@MainActor
final class MenuBarWindowPlacementTests: XCTestCase {
    func testClampedFrameMovesLeftOverflowIntoVisibleFrame() {
        let visibleFrame = NSRect(x: 0, y: 0, width: 1440, height: 878)
        let frame = NSRect(x: -180, y: 100, width: 860, height: 720)

        let clamped = MenuBarWindowPlacementAccessor.Coordinator.clampedFrame(
            frame,
            to: visibleFrame
        )

        XCTAssertEqual(clamped, NSRect(x: 0, y: 100, width: 860, height: 720))
    }

    func testClampedFrameMovesRightAndBottomOverflowIntoNonzeroVisibleFrame() {
        let visibleFrame = NSRect(x: 1440, y: -40, width: 1600, height: 1200)
        let frame = NSRect(x: 2960, y: -100, width: 300, height: 1400)

        let clamped = MenuBarWindowPlacementAccessor.Coordinator.clampedFrame(
            frame,
            to: visibleFrame
        )

        XCTAssertEqual(clamped, NSRect(x: 2740, y: -40, width: 300, height: 1200))
    }

    func testClampedFrameReducesOversizedWindowAndIsIdempotent() {
        let visibleFrame = NSRect(x: -1920, y: 0, width: 1920, height: 1080)
        let oversized = NSRect(x: -2000, y: -100, width: 2200, height: 1400)

        let clamped = MenuBarWindowPlacementAccessor.Coordinator.clampedFrame(
            oversized,
            to: visibleFrame
        )
        let reclamped = MenuBarWindowPlacementAccessor.Coordinator.clampedFrame(
            clamped,
            to: visibleFrame
        )

        XCTAssertEqual(clamped, NSRect(x: -1920, y: 0, width: 1920, height: 1080))
        XCTAssertEqual(reclamped, clamped)
    }

    func testClampedFrameLeavesFrameAloneWhenVisibleFrameIsInvalid() {
        let frame = NSRect(x: -100, y: 20, width: 860, height: 720)

        XCTAssertEqual(
            MenuBarWindowPlacementAccessor.Coordinator.clampedFrame(
                frame,
                to: .zero
            ),
            frame
        )
    }
}
