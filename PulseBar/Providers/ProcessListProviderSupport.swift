import Foundation
import Darwin

private final class ProcessOutputAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ newData: Data) {
        lock.lock()
        data.append(newData)
        lock.unlock()
    }

    var value: Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

public enum ProcessListProviderSupport {
    /// Typed as `@Sendable` so actors can use these as default `ProcessRunner` values under Swift 6.
    public static let cpuProcessOutput: @Sendable () throws -> String = {
        try runPSOutput(arguments: ["-axo", "pid=,%cpu=,comm="])
    }

    public static let memoryProcessOutput: @Sendable () throws -> String = {
        try runPSOutput(arguments: ["-axo", "pid=,rss=,comm="])
    }

    /// Runs blocking work on a dispatch queue so it can't occupy one of the few
    /// threads in the Swift cooperative pool.
    public static func runBlocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result(catching: work))
            }
        }
    }

    public static func runPSOutput(arguments: [String], timeout: TimeInterval = 5) throws -> String {
        try runProcessOutput(
            executableURL: URL(fileURLWithPath: "/bin/ps"),
            arguments: arguments,
            timeout: timeout
        )
    }

    /// Runs a subprocess while draining both pipes concurrently. Keeping this
    /// seam internal makes timeout and oversized-output behavior testable for
    /// process-list and disk providers.
    static func runProcessOutput(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval
    ) throws -> String {
        guard timeout > 0 else {
            throw ProviderError.unavailable("Process timeout must be positive")
        }

        let executableName = executableURL.lastPathComponent.isEmpty
            ? executableURL.path
            : executableURL.lastPathComponent

        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        try process.run()

        let stdout = ProcessOutputAccumulator()
        let stderr = ProcessOutputAccumulator()
        let outputGroup = DispatchGroup()
        outputGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            stdout.append(outputPipe.fileHandleForReading.readDataToEndOfFile())
            outputGroup.leave()
        }
        outputGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            stderr.append(errorPipe.fileHandleForReading.readDataToEndOfFile())
            outputGroup.leave()
        }

        // `waitUntilExit` has no timeout, so perform it off-thread and bound
        // the wait here. This also leaves the pipe drainers free to make progress.
        let processGroup = DispatchGroup()
        processGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            process.waitUntilExit()
            processGroup.leave()
        }

        let timedOut = processGroup.wait(timeout: .now() + timeout) == .timedOut
        if timedOut {
            process.terminate()
            if processGroup.wait(timeout: .now() + 0.25) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = processGroup.wait(timeout: .now() + 0.25)
            }
        }

        // Once the child is reaped, both write ends are closed and the readers
        // complete. Do not close a handle while a drainer is still reading it;
        // this can truncate output and races with FileHandle's read operation.
        let outputDrained = outputGroup.wait(timeout: .now() + 1) == .success
        if outputDrained {
            outputPipe.fileHandleForReading.closeFile()
            errorPipe.fileHandleForReading.closeFile()
        } else {
            throw ProviderError.unavailable("\(executableName) output cleanup timed out")
        }

        if timedOut {
            throw ProviderError.unavailable("\(executableName) timed out after \(timeout) seconds")
        }

        guard process.terminationStatus == 0 else {
            let errorOutput = String(data: stderr.value, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let message = errorOutput?.isEmpty == false
                ? errorOutput!
                : "\(executableName) exited with status \(process.terminationStatus)"
            throw ProviderError.unavailable(message)
        }

        guard let output = String(data: stdout.value, encoding: .utf8) else {
            throw ProviderError.parsingFailed("Unable to decode \(executableName) output")
        }
        return output
    }

    static func parseLegacyCPULine(_ trimmed: String) -> (name: String, value: Double)? {
        guard let cpuStart = trimmed.firstIndex(where: { !$0.isWhitespace }) else {
            return nil
        }
        guard let splitIndex = trimmed[cpuStart...].firstIndex(where: \.isWhitespace) else {
            return nil
        }

        let cpuToken = String(trimmed[cpuStart..<splitIndex])
            .replacingOccurrences(of: ",", with: ".")
        guard let cpuPercent = Double(cpuToken), cpuPercent >= 0 else {
            return nil
        }

        let nameToken = trimmed[splitIndex...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !nameToken.isEmpty else { return nil }
        return (nameToken, cpuPercent)
    }
}
