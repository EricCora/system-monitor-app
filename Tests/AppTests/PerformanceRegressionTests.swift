import AppKit
import Combine
import SwiftUI
import XCTest
@testable import PulseBarApp
import PulseBarCore

@MainActor
final class PerformanceRegressionTests: XCTestCase {
    func testAppDoesNotUseSwiftUIAppLifecycle() {
        // A SwiftUI app whose only scene is `Settings` creates that window at launch.
        XCTAssertFalse((PulseBarApp.self as Any.Type) is any App.Type)
    }

    func testClosingSettingsReleasesItsWindow() async throws {
        _ = NSApplication.shared
        let coordinator = makeCoordinator()
        coordinator.showFullSettingsWindow()
        XCTAssertTrue(coordinator.hasLiveSettingsWindow)

        let window = try XCTUnwrap(NSApp.windows.first { $0.title == "PulseBar Settings" })
        window.close()

        let released = await condition(within: 2) { !coordinator.hasLiveSettingsWindow }
        XCTAssertTrue(released, "a closed Settings window must not keep observing telemetry")
    }

    func testCoordinatorStaysSilentWhileNoSurfaceIsVisible() async {
        let coordinator = makeCoordinator()
        var notifications = 0
        let subscription = coordinator.objectWillChange.sink { notifications += 1 }
        defer { subscription.cancel() }

        await coordinator.applyTemperatureSamples(from: reading(), at: Date())
        XCTAssertEqual(notifications, 0, "hidden surfaces must not trigger coordinator updates")

        coordinator.setDashboardVisible(true)
        await coordinator.applyTemperatureSamples(from: reading(), at: Date())
        XCTAssertGreaterThan(notifications, 0, "visible surfaces still need updates")
        coordinator.setDashboardVisible(false)
    }

    func testLatestValuesPublishBeforePersistenceCompletes() async {
        let gate = PersistenceGate()
        let coordinator = makeCoordinator(metricPersistence: { _, _ in await gate.wait() })

        let ingest = Task { await coordinator.applyTemperatureSamples(from: reading(), at: Date()) }
        let published = await condition(within: 2) {
            coordinator.latestSamples[.temperaturePrimaryCelsius]?.value == 55
        }
        await gate.open()
        await ingest.value

        XCTAssertTrue(published, "fresh values must reach the UI while the history write is still pending")
    }

    func testTemperatureSnapshotPersistsAtMostOncePerMinute() {
        let suite = "pulsebar.perf.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let controller = SettingsController(defaults: defaults)

        controller.persistLatestTemperatureSnapshot(snapshot(capturedAt: start), now: start)
        controller.persistLatestTemperatureSnapshot(snapshot(capturedAt: start.addingTimeInterval(10)), now: start.addingTimeInterval(10))

        let stored = SettingsController(defaults: defaults).loadLatestTemperatureSnapshot()
        XCTAssertEqual(stored?.capturedAt, start, "writes inside the throttle window must not reach UserDefaults")

        controller.persistLatestTemperatureSnapshot(snapshot(capturedAt: start.addingTimeInterval(61)), now: start.addingTimeInterval(61))
        let later = SettingsController(defaults: defaults).loadLatestTemperatureSnapshot()
        XCTAssertEqual(later?.capturedAt, start.addingTimeInterval(61))
    }

    func testCPUStoresSkipRenderModelsWhileInactive() {
        let usage = CPUUsageSurfaceStore()
        let load = CPULoadSurfaceStore()
        usage.setRenderingActive(false)
        load.setRenderingActive(false)

        for offset in 0..<3 {
            let date = Date(timeIntervalSince1970: 1_800_000_000 + Double(offset * 60))
            let samples = [
                MetricSample(metricID: .cpuUserPercent, timestamp: date, value: 10, unit: .percent),
                MetricSample(metricID: .cpuSystemPercent, timestamp: date, value: 5, unit: .percent),
                MetricSample(metricID: .cpuLoadAverage1, timestamp: date, value: 1, unit: .scalar),
                MetricSample(metricID: .cpuLoadAverage5, timestamp: date, value: 1, unit: .scalar),
                MetricSample(metricID: .cpuLoadAverage15, timestamp: date, value: 1, unit: .scalar)
            ]
            usage.appendSamples(samples, at: date)
            load.appendSamples(samples, at: date)
        }

        XCTAssertTrue(usage.snapshot.renderModel.isEmpty)
        XCTAssertTrue(load.snapshot.renderModel.isEmpty)

        usage.setRenderingActive(true)
        load.setRenderingActive(true)
        XCTAssertFalse(usage.snapshot.renderModel.isEmpty)
        XCTAssertFalse(load.snapshot.renderModel.isEmpty)
    }

    func testDashboardPanelSurvivesHideWithoutContent() throws {
        _ = NSApplication.shared
        let coordinator = makeCoordinator()
        let controller = MenuBarPanelController(coordinator: coordinator)
        defer { controller.shutdown() }

        controller.showDashboard()
        let firstPanel = try XCTUnwrap(controller.panel)
        XCTAssertTrue(controller.isDashboardContentPresented)

        controller.hideDashboard()
        XCTAssertTrue(controller.panel === firstPanel, "reopening must reuse the panel")
        XCTAssertFalse(controller.isDashboardContentPresented, "a hidden dashboard must not keep live content")

        controller.showDashboard()
        XCTAssertTrue(controller.panel === firstPanel)
        XCTAssertTrue(controller.isDashboardContentPresented)
        controller.hideDashboard()
    }

    func testMainMenuKeepsQuitSettingsAndEditingShortcuts() {
        let delegate = PulseBarApplicationDelegate()
        let items = PulseBarMainMenu.make(delegate: delegate).items.flatMap { $0.submenu?.items ?? [] }
        let shortcuts = Set(items.map(\.keyEquivalent))

        XCTAssertTrue(shortcuts.isSuperset(of: ["q", ",", "w", "x", "c", "v", "a", "z"]))
    }

    func testMenuBarStorePublishesOnlyRealChanges() {
        let store = MenuBarSummaryStore()
        var publishes = 0
        let subscription = store.objectWillChange.sink { publishes += 1 }
        defer { subscription.cancel() }
        let chip = MenuBarChipModel(
            metric: .temperature,
            style: .value,
            color: .blue,
            valueText: "55°C",
            fullText: "TMP 55°C",
            batteryTimeText: "--:--",
            sparklineValues: []
        )

        store.update(MenuBarSummarySnapshot(chips: [chip], displayMode: .balanced))
        store.update(MenuBarSummarySnapshot(chips: [chip], displayMode: .balanced))

        XCTAssertEqual(publishes, 1)
    }

    func testMenuBarSummaryOmitsSparklinesForStylesThatDoNotDrawThem() async {
        let coordinator = makeCoordinator()
        coordinator.showTemperatureInMenu = true
        coordinator.setMenuBarMetricStyle(.value, for: .temperature)
        await coordinator.applyTemperatureSamples(from: reading(), at: Date())

        let chip = coordinator.menuBarSummarySnapshot().chips.first { $0.metric == .temperature }
        XCTAssertNotNil(chip)
        XCTAssertEqual(chip?.sparklineValues, [])
        XCTAssertEqual(coordinator.menuBarSummaryStore.snapshot.chips.first { $0.metric == .temperature }?.valueText, chip?.valueText)
    }

    func testMenuBarCPUSparklineWorksWhileRenderModelsAreInactive() {
        let store = CPUUsageSurfaceStore()
        store.setRenderingActive(false)
        for offset in 0..<3 {
            let date = Date(timeIntervalSince1970: 1_800_000_000 + Double(offset * 60))
            store.appendSamples([
                MetricSample(metricID: .cpuUserPercent, timestamp: date, value: 10, unit: .percent),
                MetricSample(metricID: .cpuSystemPercent, timestamp: date, value: 5, unit: .percent)
            ], at: date)
        }

        XCTAssertEqual(store.recentTotalValues(limit: 2), [15, 15])
    }

    func testQuitFlushesBufferedTemperatureSnapshot() {
        let suite = "pulsebar.perf.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let controller = SettingsController(defaults: defaults)

        controller.persistLatestTemperatureSnapshot(snapshot(capturedAt: start), now: start)
        controller.persistLatestTemperatureSnapshot(snapshot(capturedAt: start.addingTimeInterval(10)), now: start.addingTimeInterval(10))
        controller.flushLatestTemperatureSnapshot()

        XCTAssertEqual(
            SettingsController(defaults: defaults).loadLatestTemperatureSnapshot()?.capturedAt,
            start.addingTimeInterval(10)
        )
    }

    func testHidingDashboardTearsDownItsViewsAndPolling() async throws {
        _ = NSApplication.shared
        let coordinator = makeCoordinator()
        let controller = MenuBarPanelController(coordinator: coordinator)
        defer { controller.shutdown() }

        controller.showDashboard()
        let appeared = await condition(within: 2) { self.pollingTask(in: coordinator) != nil }
        XCTAssertTrue(appeared, "showing the dashboard must start its process polling")
        coordinator.setDashboardSection(.cpu)

        controller.hideDashboard()
        XCTAssertNil(pollingTask(in: coordinator))
        // Only DashboardView.onDisappear resets the section, so this proves the view left.
        let disappeared = await condition(within: 2) { coordinator.dashboardSection == .overview }
        XCTAssertTrue(disappeared, "hiding must remove the dashboard's SwiftUI views")
    }

    func testPreparingForTerminationSavesHistoryAndClosesDatabases() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let metricURL = root.appendingPathComponent("metric-history.sqlite")
        let suite = "pulsebar.perf.\(UUID().uuidString)"
        let coordinator = AppCoordinator(
            defaults: UserDefaults(suiteName: suite)!,
            helperReachabilityProbe: { false },
            metricHistoryDatabaseURL: metricURL,
            memoryHistoryDatabaseURL: root.appendingPathComponent("memory-history.sqlite3"),
            temperatureHistoryDatabaseURL: root.appendingPathComponent("temperature-history.sqlite3")
        )
        await coordinator.applyTemperatureSamples(from: reading(), at: Date())

        await coordinator.prepareForTermination()

        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertFalse(names.contains { $0.hasSuffix("-wal") || $0.hasSuffix("-shm") }, "found sidecars: \(names)")
    }

    private func pollingTask(in coordinator: AppCoordinator) -> Any? {
        guard let child = Mirror(reflecting: coordinator).children.first(where: { $0.label == "cpuProcessPollingTask" })?.value else {
            return nil
        }
        return Mirror(reflecting: child).children.first?.value
    }

    // MARK: Helpers

    private func makeCoordinator(
        metricPersistence: (@Sendable ([MetricSample], Date) async -> Void)? = nil
    ) -> AppCoordinator {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let suite = "pulsebar.perf.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return AppCoordinator(
            defaults: defaults,
            helperReachabilityProbe: { false },
            metricHistoryDatabaseURL: root.appendingPathComponent("metric-history.sqlite"),
            memoryHistoryDatabaseURL: root.appendingPathComponent("memory-history.sqlite3"),
            temperatureHistoryDatabaseURL: root.appendingPathComponent("temperature-history.sqlite3"),
            metricPersistence: metricPersistence
        )
    }

    private func reading() -> PowermetricsTemperatureReading {
        PowermetricsTemperatureReading(
            primaryCelsius: 55,
            maxCelsius: 60,
            sensorCount: 0,
            sensors: [],
            channels: [],
            source: "test"
        )
    }

    private func snapshot(capturedAt: Date) -> LatestTemperatureSnapshot {
        LatestTemperatureSnapshot(
            channels: [],
            temperatureSensors: [],
            lastSuccessMessage: nil,
            sourceDiagnostics: [],
            fanHealthy: false,
            channelsAvailable: [],
            activeSourceChain: [],
            fanParityGateBlocked: false,
            fanParityGateMessage: nil,
            capturedAt: capturedAt
        )
    }

    private func condition(within timeout: TimeInterval, _ check: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if check() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return check()
    }
}

private actor PersistenceGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}
