import Foundation
import XCTest
@testable import PulseBarCore

final class ProcessListProviderSupportTests: XCTestCase {
    func testRunProcessOutputDrainsLargeStdoutAndStderr() throws {
        let script = "import sys; sys.stdout.write('x' * 2000000); sys.stderr.write('e' * 2000000)"

        let output = try ProcessListProviderSupport.runProcessOutput(
            executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-c", script],
            timeout: 5
        )

        XCTAssertEqual(output.count, 2_000_000)
    }

    func testRunProcessOutputTerminatesAProcessThatExceedsTimeout() throws {
        let start = Date()

        XCTAssertThrowsError(
            try ProcessListProviderSupport.runProcessOutput(
                executableURL: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "exec sleep 2"],
                timeout: 0.05
            )
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("timed out"))
        }

        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

}
