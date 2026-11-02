import PulseBarCore
import SwiftUI

struct RailTemperatureScreen: View {
    let coordinator: AppCoordinator
    @ObservedObject var paneController: DetachedMetricsPaneController
    @ObservedObject var store: TemperatureFeatureStore
    @State private var hostWindow: NSWindow?
    @State private var showsAllSensors = false
    @State private var compareMode = false
    @State private var compareRevision = 0

    /// Hottest group first.
    private var groups: [TemperatureSensorGroup] {
        store.groupedSensors.sorted { value(.max, in: $0) > value(.max, in: $1) }
    }

    private var hottestText: String {
        let hottest = groups.first.map { value(.max, in: $0) }
        return hottest.map { "hottest \(RailFormat.celsius($0))" } ?? ""
    }

    private var sensors: [SensorReading] {
        store.visibleSensors
            .filter { $0.channelType == .temperatureCelsius }
            .sorted { $0.value > $1.value }
    }

    var body: some View {
        RailScreen(
            heading: "TEMPERATURE  \(coordinator.latestThermalState().label.lowercased())  \(hottestText)",
            windows: coordinator.visibleChartWindows,
            window: Binding(
                get: { coordinator.selectedTemperatureHistoryWindow },
                set: { coordinator.selectedTemperatureHistoryWindow = $0 }
            )
        ) {
            RailHistoryChart(
                refreshID: "\(coordinator.selectedTemperatureHistoryWindow.rawValue)-\(coordinator.metricHistoryRevision / RailRefresh.historyQueryEveryBatches)-\(coordinator.chartSmoothingAlpha)",
                legend: [RailChartLegendItem(title: "primary sensor", color: RailTheme.accent)],
                accessibilityText: "Primary temperature over time"
            ) {
                let window = coordinator.selectedTemperatureHistoryWindow
                let samples = await coordinator.series(for: .temperaturePrimaryCelsius, window: window, maxPoints: 240)
                return PreparedTimeSeriesChartModel.fromCompactTemperature(
                    samples: samples,
                    key: "primary.temperature",
                    label: "Primary temperature",
                    color: RailTheme.accent,
                    window: window,
                    smoothingAlpha: coordinator.chartSmoothingAlpha
                )
            }

            if store.usingPersistedSnapshot, let capturedAt = store.latestCapturedAt {
                RailStatusNotes(messages: ["Showing last known sensors from \(capturedAt.formatted(date: .omitted, time: .standard))."])
            }

            if !groups.isEmpty {
                groupTable
            } else {
                fallbackList
            }

            footer

            if showsAllSensors {
                allSensorsList
            }

            if coordinator.privilegedTemperatureEnabled && !store.privilegedTemperatureHealthy {
                Button("Retry enhanced sensors") {
                    coordinator.retryPrivilegedTemperatureNow()
                }
                .font(RailTheme.font(12))
            }
        }
        .background(RailWindowReader(window: $hostWindow))
        .task(id: store.visibleSensors.map(\.id).joined(separator: ",")) {
            synchronizeSelection()
        }
        .onDisappear {
            paneController.closeIfActive(family: .temperature)
        }
    }

    private var groupTable: some View {
        VStack(spacing: 0) {
            groupGrid(name: "GROUP", count: "SENSORS", min: "MIN", avg: "AVG", max: "MAX ↓", isHeader: true)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(RailTheme.line).frame(height: 1)
                }
            ForEach(groups) { group in
                Button {
                    select(group)
                } label: {
                    groupGrid(
                        name: isCompared(group) ? "✓ \(group.category.label)" : group.category.label,
                        count: "\(group.channels.count)",
                        min: RailFormat.celsius(value(.min, in: group)),
                        avg: RailFormat.celsius(value(.avg, in: group)),
                        max: RailFormat.celsius(value(.max, in: group)),
                        isHeader: false
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(RailTheme.line).frame(height: 1)
                }
                .help(compareMode ? "Add to comparison" : "Open zoomable chart")
            }
        }
    }

    private func groupGrid(name: String, count: String, min: String, avg: String, max: String, isHeader: Bool) -> some View {
        HStack(spacing: 0) {
            Text(name)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(count).frame(width: 80, alignment: .trailing)
            Text(min).frame(width: 90, alignment: .trailing)
            Text(avg).frame(width: 90, alignment: .trailing)
            Text(max)
                .foregroundStyle(isHeader ? RailTheme.accent : RailTheme.text)
                .frame(width: 90, alignment: .trailing)
        }
        .font(RailTheme.font(isHeader ? 11 : 13))
        .foregroundStyle(isHeader ? RailTheme.muted : RailTheme.text)
        .frame(minHeight: isHeader ? 26 : 38)
    }

    @ViewBuilder
    private var fallbackList: some View {
        let rows = coordinator.fallbackTemperatureRows()
        if rows.isEmpty {
            Text(emptyText)
                .font(RailTheme.font(12))
                .foregroundStyle(RailTheme.muted)
        } else {
            VStack(spacing: 0) {
                ForEach(rows, id: \.name) { row in
                    RailKeyValueRow(title: row.name, value: RailFormat.celsius(row.celsius))
                }
            }
        }
    }

    private var emptyText: String {
        if coordinator.privilegedTemperatureEnabled && !store.privilegedTemperatureHealthy {
            return "Enhanced sensors are unavailable right now, so only macOS thermal state is shown."
        }
        if !coordinator.hiddenTemperatureSensorIDs.isEmpty {
            return "All current sensors are hidden."
        }
        return "Only macOS thermal state is available."
    }

    private var footer: some View {
        HStack(spacing: 16) {
            if store.fanParityGateBlocked {
                Text("Fans: no RPM reading on this Mac")
            } else if let fan = fanText {
                Text(fan)
            }
            Spacer(minLength: 8)
            footerButton(compareMode ? "Done comparing" : "Compare") {
                compareMode.toggle()
                if !compareMode, !coordinator.comparedTemperatureRows().isEmpty, let hostWindow {
                    paneController.pin(.temperatureCompare, coordinator: coordinator, parentWindow: hostWindow)
                }
            }
            footerButton(showsAllSensors ? "Hide sensors" : "Show all \(sensors.count) sensors") {
                showsAllSensors.toggle()
            }
            if !coordinator.hiddenTemperatureSensorIDs.isEmpty {
                footerButton("Restore \(coordinator.hiddenTemperatureSensorIDs.count) hidden") {
                    coordinator.resetHiddenTemperatureSensors()
                }
            }
        }
        .font(RailTheme.font(11))
        .foregroundStyle(RailTheme.muted)
    }

    private var fanText: String? {
        let fans = store.visibleSensors.filter { $0.channelType == .fanRPM }
        guard !fans.isEmpty else { return nil }
        return "Fans: " + fans.map { String(format: "%.0f rpm", $0.value) }.joined(separator: ", ")
    }

    private func footerButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .foregroundStyle(RailTheme.accent)
    }

    private var allSensorsList: some View {
        VStack(spacing: 0) {
            ForEach(sensors, id: \.id) { sensor in
                HStack(spacing: 12) {
                    Button {
                        coordinator.selectedTemperatureSensorID = sensor.id
                        if let hostWindow {
                            paneController.pin(.temperature(sensorID: sensor.id), coordinator: coordinator, parentWindow: hostWindow)
                        }
                    } label: {
                        HStack {
                            Text(sensor.displayName)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(sensor.category.label)
                                .foregroundStyle(RailTheme.muted)
                            Spacer(minLength: 12)
                            Text(RailFormat.celsius(sensor.value))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Open zoomable chart")

                    Button {
                        coordinator.hideTemperatureSensor(sensorID: sensor.id)
                    } label: {
                        Image(systemName: "eye.slash")
                            .foregroundStyle(RailTheme.muted)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Hide this sensor")
                    .accessibilityLabel("Hide \(sensor.displayName)")
                }
                .font(RailTheme.font(12))
                .frame(minHeight: 26)
            }
        }
    }

    private func value(_ statistic: TemperatureAggregateStatistic, in group: TemperatureSensorGroup) -> Double {
        let values = group.channels.filter { $0.channelType == .temperatureCelsius }.map(\.value)
        return statistic.value(from: values) ?? 0
    }

    /// The row a group opens or compares: its hottest reading where there is one.
    private func primaryRow(of group: TemperatureSensorGroup) -> TemperatureAggregateRow? {
        group.aggregateRows.first { $0.statistic == .max } ?? group.aggregateRows.first
    }

    private func isCompared(_ group: TemperatureSensorGroup) -> Bool {
        _ = compareRevision
        guard compareMode, let row = primaryRow(of: group) else { return false }
        return coordinator.comparedTemperatureSensorIDs.contains(row.id)
    }

    private func select(_ group: TemperatureSensorGroup) {
        guard let row = primaryRow(of: group) else { return }
        if compareMode {
            coordinator.toggleComparedTemperatureSensor(sensorID: row.id)
            compareRevision += 1
        } else {
            coordinator.comparedTemperatureSensorIDs = [row.id]
            if let hostWindow {
                paneController.pin(.temperatureCompare, coordinator: coordinator, parentWindow: hostWindow)
            }
        }
    }

    private func synchronizeSelection() {
        if coordinator.selectedSensorReading() == nil {
            coordinator.selectedTemperatureSensorID = TemperaturePaneModel.preferredDefaultSensorID(
                from: store.visibleSensors
            ) ?? store.visibleSensors.first?.id ?? ""
        }
        coordinator.comparedTemperatureSensorIDs = coordinator.comparedTemperatureSensorIDs
        paneController.reconcileTemperatureSensors(Set(store.visibleSensors.map(\.id)))
        if store.visibleSensors.isEmpty {
            paneController.closePanel(clearSelection: false)
        }
    }
}
