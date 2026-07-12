import XCTest
@testable import PulseBarApp

final class AppLifecycleRelaunchCommandTests: XCTestCase {
    func testBundleRelaunchCommandReopensAppAfterCurrentProcessExits() {
        let command = AppLifecycleRelaunchCommand.bundle(
            processID: 12345,
            bundleURL: URL(fileURLWithPath: "/Applications/PulseBar.app")
        )

        XCTAssertEqual(command.executableURL.path, "/usr/bin/nohup")
        XCTAssertEqual(command.arguments[0], "/bin/sh")
        XCTAssertEqual(command.arguments[1], "-c")
        XCTAssertTrue(command.arguments[2].contains("/bin/kill -0 \"$1\""))
        XCTAssertTrue(command.arguments[2].contains("/usr/bin/open -n \"$2\""))
        XCTAssertEqual(command.arguments[3], "pulsebar-restart")
        XCTAssertEqual(command.arguments[4], "12345")
        XCTAssertEqual(command.arguments[5], "/Applications/PulseBar.app")
    }

    func testExecutableRelaunchCommandResolvesRelativeExecutableBeforeRestarting() {
        let command = AppLifecycleRelaunchCommand.executable(
            processID: 67890,
            executablePath: ".build/debug/PulseBarApp",
            arguments: ["--sample"],
            currentDirectoryURL: URL(fileURLWithPath: "/tmp/PulseBar")
        )

        XCTAssertEqual(command.executableURL.path, "/usr/bin/nohup")
        XCTAssertEqual(command.arguments[0], "/bin/sh")
        XCTAssertEqual(command.arguments[1], "-c")
        XCTAssertTrue(command.arguments[2].contains("shift; exec \"$@\""))
        XCTAssertEqual(command.arguments[3], "pulsebar-restart")
        XCTAssertEqual(command.arguments[4], "67890")
        XCTAssertEqual(command.arguments[5], "/tmp/PulseBar/.build/debug/PulseBarApp")
        XCTAssertEqual(command.arguments[6], "--sample")
    }
}
