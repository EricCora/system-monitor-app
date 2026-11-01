import XCTest
@testable import PulseBarApp
import PulseBarCore

@MainActor
final class HoverPreviewPersistenceTests: XCTestCase {
    func testCPUPreviewDoesNotMutatePersistedDefaultSelection() async throws {
        try await withIsolatedCoordinator { coordinator in
            let controller = DetachedMetricsPaneController()

            coordinator.selectedCPUPaneChart = .usage
            controller.setPreviewTargetForTesting(.cpu(chart: .loadAverage))

            XCTAssertEqual(coordinator.selectedCPUPaneChart, .usage)
            XCTAssertEqual(controller.activeTarget, .cpu(chart: .loadAverage))
        }
    }

    func testMemoryPreviewDoesNotMutatePersistedDefaultSelection() async throws {
        try await withIsolatedCoordinator { coordinator in
            let controller = DetachedMetricsPaneController()

            coordinator.selectedMemoryPaneChart = .composition
            controller.setPreviewTargetForTesting(.memory(chart: .swap))

            XCTAssertEqual(coordinator.selectedMemoryPaneChart, .composition)
            XCTAssertEqual(controller.activeTarget, .memory(chart: .swap))
        }
    }

    func testMetricHistorySeriesFallsBackToInMemoryStoreWhenPersistentHistoryUnavailable() async throws {
        try await withIsolatedCoordinator { coordinator in
            let telemetryStore = try XCTUnwrap(mirrorChild(named: "telemetryStore", in: coordinator) as? TelemetryStore)
            let timeSeriesStore = try XCTUnwrap(mirrorChild(named: "store", in: coordinator) as? TimeSeriesStore)
            let metricID = MetricID.networkInterfaceInBytesPerSec("codex-test0")
            let timestamp = Date().addingTimeInterval(30)

            await timeSeriesStore.append([
                MetricSample(metricID: metricID, timestamp: timestamp, value: 4.2, unit: .bytesPerSecond)
            ])

            let deadline = Date().addingTimeInterval(2)
            while Date() < deadline {
                telemetryStore.setHistoryStartupStatus(metric: "History unavailable", memory: nil, temperature: nil)
                let history = await coordinator.metricHistorySeries(for: metricID, window: .oneHour, maxPoints: 10_000)
                if history.contains(where: {
                    abs($0.timestamp.timeIntervalSince(timestamp)) < 0.001
                        && abs($0.value - 4.2) < 0.001
                        && $0.unit == .bytesPerSecond
                }) {
                    return
                }
                try await Task.sleep(nanoseconds: 50_000_000)
            }

            XCTFail("Expected fallback metric history to include the injected in-memory sample")
        }
    }

    private func makeCoordinator(in temporaryRoot: URL) -> AppCoordinator {
        AppCoordinator(
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            metricHistoryDatabaseURL: temporaryRoot.appendingPathComponent("metric-history.sqlite"),
            memoryHistoryDatabaseURL: temporaryRoot.appendingPathComponent("memory-history.sqlite3"),
            temperatureHistoryDatabaseURL: temporaryRoot.appendingPathComponent("temperature-history.sqlite3")
        )
    }

    private func waitForStartupAndShutdown(_ coordinator: AppCoordinator) async {
        if let startupTask = mirrorChild(named: "startupTask", in: coordinator) as? Task<Void, Never> {
            await startupTask.value
        }
        await coordinator.shutdown()
    }

    private func withIsolatedCoordinator(
        _ body: (AppCoordinator) async throws -> Void
    ) async throws {
        try await withUniqueTemporaryDirectory { temporaryRoot in
            let previousTestConfigurationPath = getenv("XCTestConfigurationFilePath").flatMap { pointer in
                String(validatingUTF8: pointer)
            }
            setenv("XCTestConfigurationFilePath", "/tmp/pulsebar-test-config", 1)
            defer {
                if let previousTestConfigurationPath {
                    setenv("XCTestConfigurationFilePath", previousTestConfigurationPath, 1)
                } else {
                    unsetenv("XCTestConfigurationFilePath")
                }
            }

            let coordinator = makeCoordinator(in: temporaryRoot)
            do {
                try await body(coordinator)
            } catch {
                await waitForStartupAndShutdown(coordinator)
                throw error
            }
            await waitForStartupAndShutdown(coordinator)
        }
    }

    private func withUniqueTemporaryDirectory(
        _ body: (URL) async throws -> Void
    ) async throws {
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: temporaryRoot) }

        try await body(temporaryRoot)
    }

    private func mirrorChild(named name: String, in value: Any) -> Any? {
        Mirror(reflecting: value).children.first(where: { $0.label == name })?.value
    }
}
