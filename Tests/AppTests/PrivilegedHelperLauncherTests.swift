import Darwin
import Foundation
import XCTest
@testable import PulseBarApp
import PulseBarCore

final class PrivilegedHelperLauncherTests: XCTestCase {
    func testCleanupCommandDoesNotKillUnrelatedPID() async throws {
        try await withUniqueTemporaryDirectory { temporaryRoot in
            let unrelatedProcess = try startSleepProcess()
            defer { stopIfRunning(unrelatedProcess) }

            let launcher = makeLauncher(temporaryRoot: temporaryRoot, pid: unrelatedProcess.processIdentifier)
            let command = await launcher.helperCleanupCommand(helperPath: "/tmp/not-the-helper")
            try runShell(command)

            XCTAssertTrue(unrelatedProcess.isRunning)
        }
    }

    func testCleanupCommandKillsOnlyMatchingHelperExecutable() async throws {
        try await withUniqueTemporaryDirectory { temporaryRoot in
            let helperProcess = try startSleepProcess()
            defer { stopIfRunning(helperProcess) }

            let launcher = makeLauncher(temporaryRoot: temporaryRoot, pid: helperProcess.processIdentifier)
            let command = await launcher.helperCleanupCommand(helperPath: "/bin/sleep")

            let terminated = expectation(description: "matching helper terminated")
            helperProcess.terminationHandler = { _ in terminated.fulfill() }
            try runShell(command)
            await fulfillment(of: [terminated], timeout: 1)
        }
    }

    private func makeLauncher(temporaryRoot: URL, pid: Int32) -> PrivilegedHelperLauncher {
        let pidURL = temporaryRoot.appendingPathComponent("helper.pid")
        try? Data("\(pid)\n".utf8).write(to: pidURL)
        let config = PrivilegedHelperConnectionConfig(
            runtimeDirectoryPath: temporaryRoot.path,
            socketPath: temporaryRoot.appendingPathComponent("helper.sock").path,
            helperLogPath: temporaryRoot.appendingPathComponent("helper.log").path,
            helperPIDPath: pidURL.path,
            expectedUID: nil
        )
        return PrivilegedHelperLauncher(connectionConfig: config)
    }

    private func startSleepProcess() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        return process
    }

    private func runShell(_ command: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    private func stopIfRunning(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        process.waitUntilExit()
    }

    private func withUniqueTemporaryDirectory(
        _ body: (URL) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrivilegedHelperLauncherTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(directory)
    }
}
