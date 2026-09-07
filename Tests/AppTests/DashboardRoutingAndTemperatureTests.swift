import XCTest
@testable import PulseBarApp
import PulseBarCore

@MainActor
final class DashboardRoutingAndTemperatureTests: XCTestCase {
    func testDirectTemperatureSamplesEvaluateAlertsExactlyOnce() async throws {
        try await withUniqueTemporaryDirectory { temporaryRoot in
            let coordinator = AppCoordinator(
                defaults: makeDefaults(),
                metricHistoryDatabaseURL: temporaryRoot.appendingPathComponent("metric-history.sqlite"),
                memoryHistoryDatabaseURL: temporaryRoot.appendingPathComponent("memory-history.sqlite3"),
                temperatureHistoryDatabaseURL: temporaryRoot.appendingPathComponent("temperature-history.sqlite3")
            )
            let startupTask = try XCTUnwrap(mirrorChild(named: "startupTask", in: coordinator) as? Task<Void, Never>)
            await startupTask.value
            let alertEngine = try XCTUnwrap(mirrorChild(named: "alertEngine", in: coordinator) as? AlertEngine)
            let deliveryCenter = try XCTUnwrap(mirrorChild(named: "alertDeliveryCenter", in: coordinator) as? AlertDeliveryCenter)
            await alertEngine.updateRules([
                AlertRule(
                    metricID: .temperatureMaxCelsius,
                    threshold: 60,
                    durationSeconds: 5,
                    isEnabled: true
                )
            ])

            let reading = PowermetricsTemperatureReading(
                primaryCelsius: 65,
                maxCelsius: 70,
                sensorCount: 1,
                source: "direct-iohid"
            )
            let start = Date(timeIntervalSince1970: 1_700_010_000)
            await coordinator.applyTemperatureSamples(from: reading, at: start)
            await coordinator.applyTemperatureSamples(from: reading, at: start.addingTimeInterval(6))
            await coordinator.applyTemperatureSamples(from: reading, at: start.addingTimeInterval(7))

            XCTAssertEqual(deliveryCenter.recentAlerts.count, 1)
            XCTAssertTrue(deliveryCenter.recentAlerts[0].body.contains("Temperature Max"))
            XCTAssertEqual(coordinator.memoryHistoryRevision, 0)
            await coordinator.shutdown()
        }
    }

    func testStartupDirectIOHIDProbePopulatesChannelsWithoutPrompting() async throws {
        let defaults = makeDefaults()
        let reading = makeDirectReading()
        let controller = SettingsController(defaults: defaults)
        controller.privilegedTemperatureEnabled = true

        try await withUniqueTemporaryDirectory { temporaryRoot in
            let coordinator = AppCoordinator(
                defaults: defaults,
                directTemperatureDataSource: FixedTemperatureDataSource(reading: reading),
                helperReachabilityProbe: { false },
                metricHistoryDatabaseURL: temporaryRoot.appendingPathComponent("metric-history.sqlite"),
                memoryHistoryDatabaseURL: temporaryRoot.appendingPathComponent("memory-history.sqlite3"),
                temperatureHistoryDatabaseURL: temporaryRoot.appendingPathComponent("temperature-history.sqlite3")
            )

            let telemetryStore = try XCTUnwrap(mirrorChild(named: "telemetryStore", in: coordinator) as? TelemetryStore)
            let matched = try await conditionMatches(within: 2) {
                let visibleNames = Set(telemetryStore.latestSensorChannels.map(\.displayName))
                return telemetryStore.privilegedTemperatureHealthy
                    && telemetryStore.usingPersistedTemperatureSnapshot == false
                    && visibleNames == Set(["CPU Die", "GPU Die"])
                    && telemetryStore.privilegedSourceDiagnostics.contains(where: { $0.source == "direct-iohid" && $0.healthy })
                    && telemetryStore.privilegedTemperatureStatusMessage?.contains("Direct IOHID") == true
            }
            let directRuntimeState = String(describing: mirrorChild(named: "directTemperatureRuntimeState", in: coordinator))
            let failureMessage = "Expected direct IOHID startup parity, got enabled=\(coordinator.privilegedTemperatureEnabled), directRuntimeState=\(directRuntimeState), status=\(telemetryStore.privilegedTemperatureStatusMessage ?? "nil"), healthy=\(telemetryStore.privilegedTemperatureHealthy), snapshot=\(telemetryStore.usingPersistedTemperatureSnapshot), channels=\(telemetryStore.latestSensorChannels.map(\.displayName)), diagnostics=\(telemetryStore.privilegedSourceDiagnostics)"
            XCTAssertTrue(
                matched,
                failureMessage
            )

            await coordinator.shutdown()
        }
    }

    func testStartupDirectIOHIDProbeMergesSMCFanTelemetryOnM1() async throws {
        let defaults = makeDefaults()
        let reading = makeDirectReading()
        let controller = SettingsController(defaults: defaults)
        controller.privilegedTemperatureEnabled = true

        let sampledAt = Date(timeIntervalSince1970: 1_700_010_200)
        let fanChannel = SensorReading(
            id: "smc:fanRPM:fan-1",
            rawName: "System Fan 1",
            displayName: "System Fan 1",
            category: .fan,
            channelType: .fanRPM,
            value: 2150,
            source: "smc",
            timestamp: sampledAt
        )
        let fanSample = AppFanTelemetrySample(
            channels: [fanChannel],
            fanCount: 1,
            hasFanHardware: true,
            diagnostic: SensorSourceDiagnostic(
                source: "smc",
                healthy: true,
                message: "Fan telemetry active (1/1 channels)",
                collectedAt: sampledAt
            )
        )

        try await withUniqueTemporaryDirectory { temporaryRoot in
            let coordinator = AppCoordinator(
                defaults: defaults,
                directTemperatureDataSource: FixedTemperatureDataSource(reading: reading),
                fanTelemetryDataSource: FixedFanTelemetryDataSource(sample: fanSample),
                helperReachabilityProbe: { false },
                metricHistoryDatabaseURL: temporaryRoot.appendingPathComponent("metric-history.sqlite"),
                memoryHistoryDatabaseURL: temporaryRoot.appendingPathComponent("memory-history.sqlite3"),
                temperatureHistoryDatabaseURL: temporaryRoot.appendingPathComponent("temperature-history.sqlite3")
            )

            let telemetryStore = try XCTUnwrap(mirrorChild(named: "telemetryStore", in: coordinator) as? TelemetryStore)
            try await waitUntil {
                telemetryStore.privilegedTemperatureHealthy
                    && telemetryStore.latestSensorChannels.contains(where: { $0.channelType == .fanRPM && $0.value == 2150 })
                    && telemetryStore.fanParityGateMessage == nil
                    && telemetryStore.privilegedSourceDiagnostics.contains(where: { $0.source == "smc" && $0.healthy })
            }

            await coordinator.shutdown()
        }
    }

    func testStartupDirectIOHIDProbeSurfacesFanPrivilegeRequirement() async throws {
        let defaults = makeDefaults()
        let reading = makeDirectReading()
        let controller = SettingsController(defaults: defaults)
        controller.privilegedTemperatureEnabled = true

        let sampledAt = Date(timeIntervalSince1970: 1_700_010_210)
        let fanSample = AppFanTelemetrySample(
            channels: [],
            fanCount: 0,
            hasFanHardware: false,
            diagnostic: SensorSourceDiagnostic(
                source: "smc",
                healthy: false,
                message: "Fan telemetry requires privileged helper access.",
                collectedAt: sampledAt
            )
        )

        try await withUniqueTemporaryDirectory { temporaryRoot in
            let coordinator = AppCoordinator(
                defaults: defaults,
                directTemperatureDataSource: FixedTemperatureDataSource(reading: reading),
                fanTelemetryDataSource: FixedFanTelemetryDataSource(sample: fanSample),
                helperReachabilityProbe: { false },
                metricHistoryDatabaseURL: temporaryRoot.appendingPathComponent("metric-history.sqlite"),
                memoryHistoryDatabaseURL: temporaryRoot.appendingPathComponent("memory-history.sqlite3"),
                temperatureHistoryDatabaseURL: temporaryRoot.appendingPathComponent("temperature-history.sqlite3")
            )

            let telemetryStore = try XCTUnwrap(mirrorChild(named: "telemetryStore", in: coordinator) as? TelemetryStore)
            try await waitUntil {
                telemetryStore.privilegedTemperatureHealthy
                    && telemetryStore.fanParityGateBlocked == false
                    && telemetryStore.fanParityGateMessage == "Fan telemetry requires privileged helper access."
            }

            await coordinator.shutdown()
        }
    }

    func testStartupDirectIOHIDProbeAppendsTemperatureHistoryPromptly() async throws {
        let defaults = makeDefaults()
        let reading = makeDirectReading()
        let controller = SettingsController(defaults: defaults)
        controller.privilegedTemperatureEnabled = true

        try await withUniqueTemporaryDirectory { temporaryRoot in
            let coordinator = AppCoordinator(
                defaults: defaults,
                directTemperatureDataSource: FixedTemperatureDataSource(reading: reading),
                helperReachabilityProbe: { false },
                metricHistoryDatabaseURL: temporaryRoot.appendingPathComponent("metric-history.sqlite"),
                memoryHistoryDatabaseURL: temporaryRoot.appendingPathComponent("memory-history.sqlite3"),
                temperatureHistoryDatabaseURL: temporaryRoot.appendingPathComponent("temperature-history.sqlite3")
            )
            let telemetryStore = try XCTUnwrap(mirrorChild(named: "telemetryStore", in: coordinator) as? TelemetryStore)

            try await waitUntil {
                !telemetryStore.latestSensorChannels.isEmpty
                    && telemetryStore.temperatureHistoryRevision >= 3
            }

            let points = await coordinator.temperatureHistorySeries(
                sensorID: "cpu-die",
                channelType: .temperatureCelsius,
                window: .oneHour,
                maxPoints: 20
            )

            XCTAssertEqual(points.map(\.value), [61])
            await coordinator.shutdown()
        }
    }

    func testStartupDirectIOHIDDeduplicatesPresentedBatterySensors() async throws {
        let defaults = makeDefaults()
        let reading = makeBatteryDuplicateReading()
        let controller = SettingsController(defaults: defaults)
        controller.privilegedTemperatureEnabled = true

        try await withUniqueTemporaryDirectory { temporaryRoot in
            let coordinator = AppCoordinator(
                defaults: defaults,
                directTemperatureDataSource: FixedTemperatureDataSource(reading: reading),
                helperReachabilityProbe: { false },
                metricHistoryDatabaseURL: temporaryRoot.appendingPathComponent("metric-history.sqlite"),
                memoryHistoryDatabaseURL: temporaryRoot.appendingPathComponent("memory-history.sqlite3"),
                temperatureHistoryDatabaseURL: temporaryRoot.appendingPathComponent("temperature-history.sqlite3")
            )

            let telemetryStore = try XCTUnwrap(mirrorChild(named: "telemetryStore", in: coordinator) as? TelemetryStore)

            let matched = try await conditionMatches(within: 2) {
                let batteryChannels = telemetryStore.latestSensorChannels.filter {
                    $0.category == .battery && $0.displayName == "Battery"
                }
                return telemetryStore.privilegedTemperatureHealthy
                    && batteryChannels.count == 1
                    && telemetryStore.latestSensorChannels.count == 2
            }

            let channelSummary = telemetryStore.latestSensorChannels.map {
                "\($0.displayName) [\($0.id)]"
            }
            XCTAssertTrue(
                matched,
                "Expected duplicate battery presentation rows to collapse, got channels=\(channelSummary)"
            )

            await coordinator.shutdown()
        }
    }

    func testDashboardSectionDefaultsToOverviewAndCardShortcutsOpenDetailSections() async throws {
        try await withUniqueTemporaryDirectory { temporaryRoot in
            let coordinator = AppCoordinator(
                defaults: makeDefaults(),
                metricHistoryDatabaseURL: temporaryRoot.appendingPathComponent("metric-history.sqlite"),
                memoryHistoryDatabaseURL: temporaryRoot.appendingPathComponent("memory-history.sqlite3"),
                temperatureHistoryDatabaseURL: temporaryRoot.appendingPathComponent("temperature-history.sqlite3")
            )

            XCTAssertEqual(coordinator.dashboardSection, .overview)

            coordinator.setDashboardSection(.network)
            XCTAssertEqual(coordinator.dashboardSection, .network)

            coordinator.openDashboardDetails(for: .sensors)
            XCTAssertEqual(coordinator.dashboardSection, .temperature)

            coordinator.resetDashboardSectionForPresentation()
            XCTAssertEqual(coordinator.dashboardSection, .overview)

            await coordinator.shutdown()
        }
    }

    func testStartupHydratesLatestTemperatureSnapshotWithoutPrompting() async throws {
        let defaults = makeDefaults()
        let snapshot = makeSnapshot()

        try await withUniqueTemporaryDirectory { temporaryRoot in
            let controller = SettingsController(defaults: defaults)
            controller.privilegedTemperatureEnabled = true
            controller.persistLatestTemperatureSnapshot(snapshot)

            let coordinator = AppCoordinator(
                defaults: defaults,
                directTemperatureDataSource: FailingTemperatureDataSource(),
                helperReachabilityProbe: { false },
                metricHistoryDatabaseURL: temporaryRoot.appendingPathComponent("metric-history.sqlite"),
                memoryHistoryDatabaseURL: temporaryRoot.appendingPathComponent("memory-history.sqlite3"),
                temperatureHistoryDatabaseURL: temporaryRoot.appendingPathComponent("temperature-history.sqlite3")
            )
            let telemetryStore = try XCTUnwrap(mirrorChild(named: "telemetryStore", in: coordinator) as? TelemetryStore)

            try await waitUntil {
                telemetryStore.usingPersistedTemperatureSnapshot
                    && telemetryStore.latestSensorChannels == snapshot.channels
                    && telemetryStore.privilegedTemperatureStatusMessage?.contains("paused until you retry") == true
            }

            await coordinator.shutdown()
        }
    }

    func testDisablingPrivilegedTemperatureClearsHydratedSnapshotState() async throws {
        let defaults = makeDefaults()
        let snapshot = makeSnapshot()

        try await withUniqueTemporaryDirectory { temporaryRoot in
            let controller = SettingsController(defaults: defaults)
            controller.privilegedTemperatureEnabled = true
            controller.persistLatestTemperatureSnapshot(snapshot)

            let coordinator = AppCoordinator(
                defaults: defaults,
                directTemperatureDataSource: FailingTemperatureDataSource(),
                helperReachabilityProbe: { false },
                metricHistoryDatabaseURL: temporaryRoot.appendingPathComponent("metric-history.sqlite"),
                memoryHistoryDatabaseURL: temporaryRoot.appendingPathComponent("memory-history.sqlite3"),
                temperatureHistoryDatabaseURL: temporaryRoot.appendingPathComponent("temperature-history.sqlite3")
            )
            let telemetryStore = try XCTUnwrap(mirrorChild(named: "telemetryStore", in: coordinator) as? TelemetryStore)
            let settingsController = try XCTUnwrap(mirrorChild(named: "settingsController", in: coordinator) as? SettingsController)

            try await waitUntil {
                telemetryStore.usingPersistedTemperatureSnapshot
                    && telemetryStore.latestSensorChannels == snapshot.channels
            }

            coordinator.privilegedTemperatureEnabled = false

            try await waitUntil {
                telemetryStore.latestSensorChannels.isEmpty
                    && telemetryStore.latestTemperatureSensors.isEmpty
                    && settingsController.loadLatestTemperatureSnapshot() == nil
            }

            await coordinator.shutdown()
        }
    }

    func testFallbackTemperatureRowsUseAggregateMetricsWhenSensorChannelsAreUnavailable() async throws {
        try await withUniqueTemporaryDirectory { temporaryRoot in
            let coordinator = AppCoordinator(
                defaults: makeDefaults(),
                metricHistoryDatabaseURL: temporaryRoot.appendingPathComponent("metric-history.sqlite"),
                memoryHistoryDatabaseURL: temporaryRoot.appendingPathComponent("memory-history.sqlite3"),
                temperatureHistoryDatabaseURL: temporaryRoot.appendingPathComponent("temperature-history.sqlite3")
            )
            let telemetryStore = try XCTUnwrap(mirrorChild(named: "telemetryStore", in: coordinator) as? TelemetryStore)
            let timestamp = Date(timeIntervalSince1970: 1_700_001_234)

            telemetryStore.latestSamples[.temperaturePrimaryCelsius] = MetricSample(
                metricID: .temperaturePrimaryCelsius,
                timestamp: timestamp,
                value: 54,
                unit: .celsius
            )
            telemetryStore.latestSamples[.temperatureMaxCelsius] = MetricSample(
                metricID: .temperatureMaxCelsius,
                timestamp: timestamp,
                value: 63,
                unit: .celsius
            )

            XCTAssertEqual(
                coordinator.fallbackTemperatureRows(),
                [
                    TemperatureSensorReading(name: "Primary", celsius: 54),
                    TemperatureSensorReading(name: "Maximum", celsius: 63)
                ]
            )

            await coordinator.shutdown()
        }
    }

    func testFallbackTemperatureRowsIgnoreInvalidAggregateMetrics() async throws {
        try await withUniqueTemporaryDirectory { temporaryRoot in
            let coordinator = AppCoordinator(
                defaults: makeDefaults(),
                metricHistoryDatabaseURL: temporaryRoot.appendingPathComponent("metric-history.sqlite"),
                memoryHistoryDatabaseURL: temporaryRoot.appendingPathComponent("memory-history.sqlite3"),
                temperatureHistoryDatabaseURL: temporaryRoot.appendingPathComponent("temperature-history.sqlite3")
            )
            let telemetryStore = try XCTUnwrap(mirrorChild(named: "telemetryStore", in: coordinator) as? TelemetryStore)
            let timestamp = Date(timeIntervalSince1970: 1_700_001_567)

            telemetryStore.latestSamples[.temperaturePrimaryCelsius] = MetricSample(
                metricID: .temperaturePrimaryCelsius,
                timestamp: timestamp,
                value: .nan,
                unit: .celsius
            )
            telemetryStore.latestSamples[.temperatureMaxCelsius] = MetricSample(
                metricID: .temperatureMaxCelsius,
                timestamp: timestamp,
                value: 61,
                unit: .celsius
            )

            XCTAssertEqual(
                coordinator.fallbackTemperatureRows(),
                [TemperatureSensorReading(name: "Maximum", celsius: 61)]
            )

            await coordinator.shutdown()
        }
    }

    func testSelectedSensorReadingExcludesHiddenSensorsFromVisibleFocus() async throws {
        try await withUniqueTemporaryDirectory { temporaryRoot in
            let coordinator = AppCoordinator(
                defaults: makeDefaults(),
                metricHistoryDatabaseURL: temporaryRoot.appendingPathComponent("metric-history.sqlite"),
                memoryHistoryDatabaseURL: temporaryRoot.appendingPathComponent("memory-history.sqlite3"),
                temperatureHistoryDatabaseURL: temporaryRoot.appendingPathComponent("temperature-history.sqlite3")
            )
            let telemetryStore = try XCTUnwrap(mirrorChild(named: "telemetryStore", in: coordinator) as? TelemetryStore)
            let timestamp = Date(timeIntervalSince1970: 1_700_001_890)

            telemetryStore.latestSensorChannels = [
                SensorReading(
                    id: "cpu-die",
                    rawName: "CPU Die",
                    displayName: "CPU Die",
                    category: .cpu,
                    channelType: .temperatureCelsius,
                    value: 66,
                    source: "test",
                    timestamp: timestamp
                ),
                SensorReading(
                    id: "gpu-die",
                    rawName: "GPU Die",
                    displayName: "GPU Die",
                    category: .gpu,
                    channelType: .temperatureCelsius,
                    value: 71,
                    source: "test",
                    timestamp: timestamp
                )
            ]

            coordinator.selectedTemperatureSensorID = "cpu-die"
            coordinator.hiddenTemperatureSensorIDs = ["cpu-die"]

            XCTAssertNil(coordinator.selectedSensorReading())
            XCTAssertEqual(coordinator.selectedSensorReading(includeHidden: true)?.id, "cpu-die")
            XCTAssertEqual(coordinator.visibleSensorChannels().map(\.id), ["gpu-die"])

            await coordinator.shutdown()
        }
    }

    func testTemperatureCompareSelectionPersistsAndReconcilesAggregateRows() {
        let defaults = makeDefaults()
        let aggregateIDs = [
            TemperatureAggregateRow.id(category: .cpu, statistic: .max),
            TemperatureAggregateRow.id(category: .cpu, statistic: .avg),
            TemperatureAggregateRow.id(category: .cpu, statistic: .min),
            TemperatureAggregateRow.id(category: .gpu, statistic: .max),
            TemperatureAggregateRow.id(category: .soc, statistic: .max),
            TemperatureAggregateRow.id(category: .storage, statistic: .max),
            TemperatureAggregateRow.id(category: .battery, statistic: .max)
        ]
        let validIDs = Set(aggregateIDs)

        let model = TemperaturePaneModel(defaults: defaults)
        for id in aggregateIDs {
            model.toggleComparedSensor(id, validIDs: validIDs)
        }

        XCTAssertEqual(model.comparedTemperatureSensorIDs, Array(aggregateIDs.prefix(6)))
        XCTAssertFalse(model.comparedTemperatureSensorIDs.contains(aggregateIDs[6]))

        model.toggleComparedSensor(aggregateIDs[1], validIDs: validIDs)
        XCTAssertEqual(model.comparedTemperatureSensorIDs, [aggregateIDs[0], aggregateIDs[2], aggregateIDs[3], aggregateIDs[4], aggregateIDs[5]])

        model.reconcileComparedSensors(validIDs: Set([aggregateIDs[0], aggregateIDs[2]]))
        XCTAssertEqual(model.comparedTemperatureSensorIDs, [aggregateIDs[0], aggregateIDs[2]])

        model.comparedTemperatureSensorIDs = [" \(aggregateIDs[2]) ", aggregateIDs[0], aggregateIDs[2], "", aggregateIDs[3]]
        let restored = TemperaturePaneModel(defaults: defaults)
        XCTAssertEqual(restored.comparedTemperatureSensorIDs, [aggregateIDs[2], aggregateIDs[0], aggregateIDs[3]])

        restored.reconcileComparedSensors(validIDs: Set([aggregateIDs[0]]))
        XCTAssertEqual(restored.comparedTemperatureSensorIDs, [aggregateIDs[0]])
    }

    func testVisibleTemperatureSensorsExcludeCalibrationAndThirtyDegreeSentinels() {
        let model = TemperaturePaneModel(defaults: makeDefaults())
        let now = Date(timeIntervalSince1970: 1_700_020_000)
        let sensors = [
            makeSensor(id: "pmu-tcal", displayName: "PMU tcal", category: .cpu, value: 51.85, timestamp: now),
            makeSensor(id: "gpu-sentinel", displayName: "GPU MTR Temp Sensor1", category: .gpu, value: 30, timestamp: now),
            makeSensor(id: "gpu-real", displayName: "GPU MTR Temp Sensor4", category: .gpu, value: 47, timestamp: now),
            makeSensor(id: "fan", displayName: "System Fan", category: .fan, channelType: .fanRPM, value: 1900, timestamp: now)
        ]

        XCTAssertEqual(model.visibleSensorChannels(from: sensors).map(\.id), ["gpu-real", "fan"])
    }

    func testPreferredDefaultTemperatureSensorPrefersCPUOverBattery() {
        let now = Date(timeIntervalSince1970: 1_700_030_000)
        let sensors = [
            makeSensor(id: "battery", displayName: "Battery", category: .battery, value: 29, timestamp: now),
            makeSensor(id: "cpu-die", displayName: "CPU Die", category: .cpu, value: 62, timestamp: now),
            makeSensor(id: "soc-die", displayName: "SoC Die", category: .soc, value: 58, timestamp: now)
        ]

        XCTAssertEqual(TemperaturePaneModel.preferredDefaultSensorID(from: sensors), "cpu-die")

        let aggregateRows = [
            TemperatureAggregateRow(
                id: TemperatureAggregateRow.id(category: .cpu, statistic: .max),
                category: .cpu,
                statistic: .max,
                displayName: "CPU Max",
                value: 62,
                sensorIDs: ["cpu-die"],
                timestamp: now,
                sourceSensorCount: 1
            ),
            TemperatureAggregateRow(
                id: TemperatureAggregateRow.id(category: .battery, statistic: .avg),
                category: .battery,
                statistic: .avg,
                displayName: "Battery",
                value: 29,
                sensorIDs: ["battery"],
                timestamp: now,
                sourceSensorCount: 1
            )
        ]
        XCTAssertEqual(
            TemperaturePaneModel.preferredDefaultAggregateRowID(from: aggregateRows),
            TemperatureAggregateRow.id(category: .cpu, statistic: .max)
        )
    }

    func testTimelineGapRangesDetectMissingIntervals() {
        let timestamps = [
            Date(timeIntervalSince1970: 0),
            Date(timeIntervalSince1970: 10),
            Date(timeIntervalSince1970: 20),
            Date(timeIntervalSince1970: 120)
        ]
        let ranges = ChartPlotGeometry.timelineGapRanges(for: timestamps)
        XCTAssertEqual(ranges.count, 1)
    }

    func testTemperatureAggregateHistoryReadsStoredAggregateSeries() async throws {
        let defaults = makeDefaults()
        let reading = makeGroupedTemperatureReading()
        let controller = SettingsController(defaults: defaults)
        controller.privilegedTemperatureEnabled = true

        try await withUniqueTemporaryDirectory { temporaryRoot in
            let coordinator = AppCoordinator(
                defaults: defaults,
                directTemperatureDataSource: FixedTemperatureDataSource(reading: reading),
                helperReachabilityProbe: { false },
                metricHistoryDatabaseURL: temporaryRoot.appendingPathComponent("metric-history.sqlite"),
                memoryHistoryDatabaseURL: temporaryRoot.appendingPathComponent("memory-history.sqlite3"),
                temperatureHistoryDatabaseURL: temporaryRoot.appendingPathComponent("temperature-history.sqlite3")
            )

            try await waitUntil {
                coordinator.temperatureAggregateRows().contains {
                    $0.id == TemperatureAggregateRow.id(category: .cpu, statistic: .avg)
                } && coordinator.temperatureHistoryRevision >= 3
            }

            let points = await coordinator.temperatureAggregateHistorySeries(
                rowID: TemperatureAggregateRow.id(category: .cpu, statistic: .avg),
                window: .oneHour,
                maxPoints: 20
            )

            XCTAssertFalse(points.isEmpty)
            XCTAssertTrue(points.allSatisfy { $0.sensorID == TemperatureAggregateRow.id(category: .cpu, statistic: .avg) })
            XCTAssertEqual(points.last?.value ?? -1, 20, accuracy: 0.01)
            await coordinator.shutdown()
        }
    }

    private func makeDefaults() -> UserDefaults {
        let suiteName = "DashboardRoutingAndTemperatureTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    private func makeSnapshot() -> LatestTemperatureSnapshot {
        let capturedAt = Date(timeIntervalSince1970: 1_700_000_987)
        return LatestTemperatureSnapshot(
            channels: [
                SensorReading(
                    id: "cpu-die",
                    rawName: "CPU Die",
                    displayName: "CPU Die",
                    category: .cpu,
                    channelType: .temperatureCelsius,
                    value: 67,
                    source: "snapshot",
                    timestamp: capturedAt
                )
            ],
            temperatureSensors: [
                TemperatureSensorReading(name: "CPU Die", celsius: 67)
            ],
            lastSuccessMessage: "Last successful privileged sample: 10:15 AM.",
            sourceDiagnostics: [
                SensorSourceDiagnostic(source: "snapshot", healthy: true, message: "restored")
            ],
            fanHealthy: false,
            channelsAvailable: [.temperatureCelsius],
            activeSourceChain: ["snapshot"],
            fanParityGateBlocked: false,
            fanParityGateMessage: nil,
            capturedAt: capturedAt
        )
    }

    private func makeSensor(
        id: String,
        displayName: String,
        category: SensorCategory,
        channelType: SensorChannelType = .temperatureCelsius,
        value: Double,
        timestamp: Date
    ) -> SensorReading {
        SensorReading(
            id: id,
            rawName: displayName,
            displayName: displayName,
            category: category,
            channelType: channelType,
            value: value,
            source: "test",
            timestamp: timestamp
        )
    }

    private func makeDirectReading() -> PowermetricsTemperatureReading {
        let timestamp = Date(timeIntervalSince1970: 1_700_010_123)
        return PowermetricsTemperatureReading(
            primaryCelsius: 61,
            maxCelsius: 67,
            sensorCount: 2,
            sensors: [
                TemperatureSensorReading(name: "CPU Die", celsius: 61),
                TemperatureSensorReading(name: "GPU Die", celsius: 67)
            ],
            channels: [
                SensorReading(
                    id: "cpu-die",
                    rawName: "CPU Die",
                    displayName: "CPU Die",
                    category: .cpu,
                    channelType: .temperatureCelsius,
                    value: 61,
                    source: "iohid",
                    timestamp: timestamp
                ),
                SensorReading(
                    id: "gpu-die",
                    rawName: "GPU Die",
                    displayName: "GPU Die",
                    category: .gpu,
                    channelType: .temperatureCelsius,
                    value: 67,
                    source: "iohid",
                    timestamp: timestamp
                )
            ],
            source: "iohid"
        )
    }

    private func makeGroupedTemperatureReading() -> PowermetricsTemperatureReading {
        let timestamp = Date(timeIntervalSince1970: 1_700_020_123)
        return PowermetricsTemperatureReading(
            primaryCelsius: 20,
            maxCelsius: 30,
            sensorCount: 3,
            sensors: [
                TemperatureSensorReading(name: "CPU 1", celsius: 10),
                TemperatureSensorReading(name: "CPU 2", celsius: 20),
                TemperatureSensorReading(name: "CPU 3", celsius: 30)
            ],
            channels: [
                SensorReading(
                    id: "cpu-1",
                    rawName: "CPU 1",
                    displayName: "CPU 1",
                    category: .cpu,
                    channelType: .temperatureCelsius,
                    value: 10,
                    source: "iohid",
                    timestamp: timestamp
                ),
                SensorReading(
                    id: "cpu-2",
                    rawName: "CPU 2",
                    displayName: "CPU 2",
                    category: .cpu,
                    channelType: .temperatureCelsius,
                    value: 20,
                    source: "iohid",
                    timestamp: timestamp
                ),
                SensorReading(
                    id: "cpu-3",
                    rawName: "CPU 3",
                    displayName: "CPU 3",
                    category: .cpu,
                    channelType: .temperatureCelsius,
                    value: 30,
                    source: "iohid",
                    timestamp: timestamp
                )
            ],
            source: "iohid"
        )
    }

    private func makeBatteryDuplicateReading() -> PowermetricsTemperatureReading {
        let timestamp = Date(timeIntervalSince1970: 1_700_010_456)
        return PowermetricsTemperatureReading(
            primaryCelsius: 32.1,
            maxCelsius: 51.9,
            sensorCount: 6,
            sensors: [
                TemperatureSensorReading(name: "Battery", celsius: 32.1),
                TemperatureSensorReading(name: "CPU Die", celsius: 51.9)
            ],
            channels: [
                SensorReading(
                    id: "gas-gauge-1",
                    rawName: "Gas Gauge Battery",
                    displayName: "Gas Gauge Battery",
                    category: .battery,
                    channelType: .temperatureCelsius,
                    value: 32.1,
                    source: "iohid",
                    timestamp: timestamp
                ),
                SensorReading(
                    id: "gas-gauge-2",
                    rawName: "Gas Gauge Battery 2",
                    displayName: "Gas Gauge Battery 2",
                    category: .battery,
                    channelType: .temperatureCelsius,
                    value: 32.1,
                    source: "iohid",
                    timestamp: timestamp
                ),
                SensorReading(
                    id: "battery-pack-1",
                    rawName: "Battery Pack",
                    displayName: "Battery Pack",
                    category: .battery,
                    channelType: .temperatureCelsius,
                    value: 32.1,
                    source: "iohid",
                    timestamp: timestamp
                ),
                SensorReading(
                    id: "battery-pack-2",
                    rawName: "Battery Pack Sensor",
                    displayName: "Battery Pack Sensor",
                    category: .battery,
                    channelType: .temperatureCelsius,
                    value: 32.1,
                    source: "iohid",
                    timestamp: timestamp
                ),
                SensorReading(
                    id: "battery-pack-3",
                    rawName: "Battery Module",
                    displayName: "Battery Module",
                    category: .battery,
                    channelType: .temperatureCelsius,
                    value: 32.1,
                    source: "iohid",
                    timestamp: timestamp
                ),
                SensorReading(
                    id: "cpu-die",
                    rawName: "CPU Die",
                    displayName: "CPU Die",
                    category: .cpu,
                    channelType: .temperatureCelsius,
                    value: 51.9,
                    source: "iohid",
                    timestamp: timestamp
                )
            ],
            source: "iohid"
        )
    }

    private func waitUntil(
        timeout: TimeInterval = 2,
        pollIntervalNanoseconds: UInt64 = 50_000_000,
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return
            }
            try await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
        XCTFail("Condition not satisfied before timeout")
    }

    private func conditionMatches(
        within timeout: TimeInterval = 2,
        pollIntervalNanoseconds: UInt64 = 50_000_000,
        condition: @escaping @MainActor () -> Bool
    ) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return true
            }
            try await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
        return condition()
    }

    private func withUniqueTemporaryDirectory(
        _ body: (URL) async throws -> Void
    ) async throws {
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)

        let previousTMPDIR = getenv("TMPDIR").flatMap { pointer in
            String(validatingUTF8: pointer)
        }
        setenv("TMPDIR", temporaryRoot.path + "/", 1)
        defer {
            if let previousTMPDIR {
                setenv("TMPDIR", previousTMPDIR, 1)
            } else {
                unsetenv("TMPDIR")
            }
            try? fileManager.removeItem(at: temporaryRoot)
        }

        try await body(temporaryRoot)
    }

    private func mirrorChild(named name: String, in value: Any) -> Any? {
        Mirror(reflecting: value).children.first(where: { $0.label == name })?.value
    }
}

private struct FixedTemperatureDataSource: TemperatureDataSource {
    let reading: PowermetricsTemperatureReading

    func readTemperatures() async throws -> PowermetricsTemperatureReading {
        reading
    }
}

private struct FailingTemperatureDataSource: TemperatureDataSource {
    func readTemperatures() async throws -> PowermetricsTemperatureReading {
        throw ProviderError.unavailable("stubbed direct IOHID failure")
    }
}

private struct FixedFanTelemetryDataSource: FanTelemetryDataSource {
    let sample: AppFanTelemetrySample

    func readFans(at timestamp: Date) -> AppFanTelemetrySample {
        sample
    }
}
