import AppKit
import Combine
import SwiftUI
import XCTest
@testable import PulseBarApp
import PulseBarCore

@MainActor
final class RailDesignTests: XCTestCase {
    // MARK: Warning states

    func testMemorySeverityFollowsPressure() {
        XCTAssertEqual(RailStatusPolicy.memory(pressurePercent: 44), .normal)
        XCTAssertEqual(RailStatusPolicy.memory(pressurePercent: 75), .warning)
        XCTAssertEqual(RailStatusPolicy.memory(pressurePercent: 90), .critical)
    }

    func testTemperatureSeverityFollowsThermalState() {
        XCTAssertEqual(RailStatusPolicy.temperature(thermalState: .nominal), .normal)
        XCTAssertEqual(RailStatusPolicy.temperature(thermalState: .fair), .normal)
        XCTAssertEqual(RailStatusPolicy.temperature(thermalState: .serious), .warning)
        XCTAssertEqual(RailStatusPolicy.temperature(thermalState: .critical), .critical)
    }

    func testDiskSeverityCoversLowSpaceAndFailingDrive() {
        let gigabyte = 1_073_741_824.0
        XCTAssertEqual(RailStatusPolicy.disk(freeBytes: 15 * gigabyte, smartStatusCode: 1), .normal)
        XCTAssertEqual(RailStatusPolicy.disk(freeBytes: 9 * gigabyte, smartStatusCode: 1), .warning)
        XCTAssertEqual(RailStatusPolicy.disk(freeBytes: 2 * gigabyte, smartStatusCode: 1), .critical)
        XCTAssertEqual(RailStatusPolicy.disk(freeBytes: 500 * gigabyte, smartStatusCode: -1), .critical)
        XCTAssertEqual(RailStatusPolicy.disk(freeBytes: nil, smartStatusCode: nil), .normal)
    }

    func testBatterySeverityIgnoresChargingAndMissingBattery() {
        XCTAssertEqual(RailStatusPolicy.battery(chargePercent: 100, isCharging: false), .normal)
        XCTAssertEqual(RailStatusPolicy.battery(chargePercent: 15, isCharging: false), .warning)
        XCTAssertEqual(RailStatusPolicy.battery(chargePercent: 8, isCharging: false), .critical)
        XCTAssertEqual(RailStatusPolicy.battery(chargePercent: 8, isCharging: true), .normal)
        XCTAssertEqual(RailStatusPolicy.battery(chargePercent: nil, isCharging: false), .normal)
    }

    // MARK: Rail rows

    func testRailShowsSixMetricsWithUniqueShortcuts() {
        let rows = RailRowsBuilder.rows(latestSamples: [:], thermalState: .nominal, throughputUnit: .bytesPerSecond)

        XCTAssertEqual(rows.map(\.section), [.cpu, .memory, .temperature, .network, .disk, .battery])
        XCTAssertEqual(Set(rows.map(\.key)).count, rows.count)
        XCTAssertFalse(rows.contains { $0.key == "," }, "comma belongs to Settings")
    }

    func testRailRowFormatsValuesAndExplainsWarnings() {
        let now = Date()
        let rows = RailRowsBuilder.rows(
            latestSamples: [
                .cpuTotalPercent: MetricSample(metricID: .cpuTotalPercent, timestamp: now, value: 52.4, unit: .percent),
                .memoryPressureLevel: MetricSample(metricID: .memoryPressureLevel, timestamp: now, value: 92, unit: .percent),
                .temperaturePrimaryCelsius: MetricSample(metricID: .temperaturePrimaryCelsius, timestamp: now, value: 66.9, unit: .celsius)
            ],
            thermalState: .nominal,
            throughputUnit: .bytesPerSecond
        )
        let bySection = Dictionary(uniqueKeysWithValues: rows.map { ($0.section, $0) })

        XCTAssertEqual(bySection[.cpu]?.value, "52%")
        XCTAssertEqual(bySection[.temperature]?.value, "67 °C")
        XCTAssertEqual(bySection[.memory]?.severity, .critical)
        XCTAssertEqual(bySection[.memory]?.note, "high pressure")
        XCTAssertNil(bySection[.temperature]?.note)
    }

    func testRepeatedProcessNamesGetTheirProcessID() {
        let names = RailProcessNames.disambiguated([
            (name: "Xcode", pid: 10),
            (name: "corespotlightd", pid: 11),
            (name: "Xcode", pid: 12)
        ])

        XCTAssertEqual(names, ["Xcode (10)", "corespotlightd", "Xcode (12)"])
    }

    func testFormattingAvoidsSpelledOutZeroAndNegativeZero() {
        XCTAssertFalse(RailFormat.rate(0, unit: .bytesPerSecond).contains("Zero"))
        XCTAssertTrue(RailFormat.rate(0, unit: .bytesPerSecond).hasPrefix("0 "))
        XCTAssertFalse(RailFormat.magnitude(-0.01, unit: .watts, zeroBelow: 0.05).contains("-"))
        XCTAssertFalse(RailFormat.magnitude(-12.5, unit: .watts, zeroBelow: 0.05).contains("-"))
    }

    // MARK: Light and dark themes

    func testThemeTextIsReadableInBothAppearances() throws {
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            let background = try luminance(of: RailTheme.background, in: appearance)

            for (label, color) in [
                ("text", RailTheme.text),
                ("muted", RailTheme.muted),
                ("accent", RailTheme.accent),
                ("critical", RailTheme.critical),
                ("secondary series", RailTheme.secondarySeries)
            ] {
                let ratio = contrast(try luminance(of: color, in: appearance), background)
                XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(label) in \(name.rawValue) is only \(ratio):1")
            }

            let selected = contrast(
                try luminance(of: RailTheme.onAccent, in: appearance),
                try luminance(of: RailTheme.accent, in: appearance)
            )
            XCTAssertGreaterThanOrEqual(selected, 4.5, "selected rail row in \(name.rawValue) is only \(selected):1")
        }
    }

    func testThemesActuallyDiffer() throws {
        let light = try XCTUnwrap(NSAppearance(named: .aqua))
        let dark = try XCTUnwrap(NSAppearance(named: .darkAqua))
        XCTAssertGreaterThan(try luminance(of: RailTheme.background, in: light), 0.8)
        XCTAssertLessThan(try luminance(of: RailTheme.background, in: dark), 0.05)
    }

    // MARK: Full window

    func testOpeningFullWindowSelectsSectionAndClosingReleasesIt() async throws {
        _ = NSApplication.shared
        let coordinator = makeCoordinator()

        coordinator.showFullWindow(section: .memory)
        XCTAssertEqual(coordinator.dashboardSection, .memory)
        XCTAssertTrue(coordinator.isFullWindowOnScreen)
        XCTAssertTrue(coordinator.hasLiveFullWindow)

        coordinator.showFullWindow(section: .disk)
        let windows = NSApp.windows.filter { $0.title == "PulseBar" && $0.isVisible }
        XCTAssertEqual(windows.count, 1, "reopening must reuse the window")
        XCTAssertEqual(coordinator.dashboardSection, .disk)

        windows.first?.close()
        let released = await condition(within: 2) { !coordinator.hasLiveFullWindow }
        XCTAssertTrue(released)
        XCTAssertFalse(coordinator.isFullWindowOnScreen)
        XCTAssertEqual(coordinator.dashboardSection, .overview)
    }

    func testCoordinatorStaysSilentWhileFullWindowIsOffScreen() async throws {
        _ = NSApplication.shared
        let coordinator = makeCoordinator()
        coordinator.showFullWindow(section: .cpu)
        defer {
            NSApp.windows.filter { $0.title == "PulseBar" }.forEach { $0.close() }
        }

        var notifications = 0
        let subscription = coordinator.objectWillChange.sink { notifications += 1 }
        defer { subscription.cancel() }
        let reading = PowermetricsTemperatureReading(
            primaryCelsius: 55,
            maxCelsius: 60,
            sensorCount: 0,
            sensors: [],
            channels: [],
            source: "test"
        )

        await coordinator.applyTemperatureSamples(from: reading, at: Date())
        XCTAssertGreaterThan(notifications, 0, "an open window needs updates")

        coordinator.setFullWindowOnScreen(false)
        notifications = 0
        await coordinator.applyTemperatureSamples(from: reading, at: Date())
        XCTAssertEqual(notifications, 0, "a minimized or covered window must not update")
    }

    func testPanelClosingLeavesFullWindowSectionAlone() async throws {
        _ = NSApplication.shared
        let coordinator = makeCoordinator()
        let controller = MenuBarPanelController(coordinator: coordinator)
        defer {
            controller.shutdown()
            NSApp.windows.filter { $0.title == "PulseBar" }.forEach { $0.close() }
        }

        controller.showDashboard()
        coordinator.showFullWindow(section: .temperature)
        controller.hideDashboard()
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(coordinator.dashboardSection, .temperature)
    }

    // MARK: Helpers

    private func makeCoordinator() -> AppCoordinator {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return AppCoordinator(
            defaults: UserDefaults(suiteName: "pulsebar.rail.\(UUID().uuidString)")!,
            helperReachabilityProbe: { false },
            metricHistoryDatabaseURL: root.appendingPathComponent("metric-history.sqlite"),
            memoryHistoryDatabaseURL: root.appendingPathComponent("memory-history.sqlite3"),
            temperatureHistoryDatabaseURL: root.appendingPathComponent("temperature-history.sqlite3")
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

    private func luminance(of color: Color, in appearance: NSAppearance) throws -> Double {
        var resolved: NSColor?
        appearance.performAsCurrentDrawingAppearance {
            resolved = NSColor(color).usingColorSpace(.sRGB)
        }
        let srgb = try XCTUnwrap(resolved)
        let channel = { (value: CGFloat) -> Double in
            let value = Double(value)
            return value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(srgb.redComponent)
            + 0.7152 * channel(srgb.greenComponent)
            + 0.0722 * channel(srgb.blueComponent)
    }

    private func contrast(_ first: Double, _ second: Double) -> Double {
        (max(first, second) + 0.05) / (min(first, second) + 0.05)
    }
}
