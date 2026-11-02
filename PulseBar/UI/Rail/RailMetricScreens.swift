import PulseBarCore
import SwiftUI

/// Shared layout of a metric screen: heading and time range, then scrolling content.
struct RailScreen<Content: View>: View {
    let heading: String
    var windows: [ChartWindow] = []
    var window: Binding<ChartWindow>?
    let content: Content

    init(
        heading: String,
        windows: [ChartWindow] = [],
        window: Binding<ChartWindow>? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.heading = heading
        self.windows = windows
        self.window = window
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(heading)
                    .font(RailTheme.font(12, weight: .medium))
                    .foregroundStyle(RailTheme.muted)
                    .lineLimit(1)
                Spacer(minLength: 16)
                if let window {
                    RailTimeRangePicker(options: windows, selection: window)
                }
            }
            .frame(height: 44)
            .padding(.horizontal, 20)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    content
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

struct RailCPUScreen: View {
    let coordinator: AppCoordinator
    @ObservedObject var paneController: DetachedMetricsPaneController
    @ObservedObject var usageStore: CPUUsageSurfaceStore
    let loadStore: CPULoadSurfaceStore
    @ObservedObject var processesStore: CPUProcessesSurfaceStore
    @ObservedObject var gpuStore: CPUGPUSurfaceStore
    @ObservedObject var fpsStore: CPUFPSSurfaceStore
    @State private var hostWindow: NSWindow?

    private var heading: String {
        var parts = [
            "CPU",
            "load \(String(format: "%.2f", usageStore.snapshot.summary.loadAverages.one))"
        ]
        if let gpu = gpuStore.snapshot.summary?.processorPercent {
            parts.append("gpu \(RailFormat.percent(gpu))")
        }
        if let fps = fpsStore.snapshot.framesPerSecond {
            parts.append("\(String(format: "%.0f", fps)) fps")
        }
        parts.append("up \(UnitsFormatter.format(usageStore.snapshot.summary.uptimeSeconds, unit: .seconds))")
        return parts.joined(separator: "  ")
    }

    private var processNames: [String] {
        RailProcessNames.disambiguated(processesStore.snapshot.entries.map { ($0.displayName, $0.pid) })
    }

    var body: some View {
        RailScreen(
            heading: heading,
            windows: coordinator.visibleChartWindows,
            window: Binding(
                get: { coordinator.compactCPUChartWindow },
                set: { coordinator.compactCPUChartWindow = $0 }
            )
        ) {
            RailChart(
                model: PreparedTimeSeriesChartModel.fromCompactCPUUsage(
                    renderModel: usageStore.snapshot.renderModel,
                    window: usageStore.snapshot.chartWindow
                ),
                legend: [
                    RailChartLegendItem(title: "user \(RailFormat.percent(usageStore.snapshot.summary.userPercent))", color: DashboardPalette.cpuUserAccent),
                    RailChartLegendItem(title: "system \(RailFormat.percent(usageStore.snapshot.summary.systemPercent))", color: DashboardPalette.cpuSystemAccent)
                ],
                trailingNote: "idle \(RailFormat.percent(usageStore.snapshot.summary.idlePercent))",
                accessibilityText: "CPU use over time",
                onExpand: { pin(.cpu(chart: .usage)) }
            )

            LazyVGrid(
                columns: [GridItem(.flexible(), spacing: 28), GridItem(.flexible(), spacing: 28)],
                alignment: .leading,
                spacing: 6
            ) {
                ForEach(usageStore.snapshot.coreSamples, id: \.metricID) { sample in
                    RailMeterRow(
                        title: coreName(sample.metricID),
                        fraction: sample.value / 100,
                        value: RailFormat.percent(sample.value),
                        titleWidth: 54
                    )
                }
            }

            RailSectionLabel(title: "PROCESSES")
            VStack(spacing: 0) {
                if processesStore.snapshot.entries.isEmpty {
                    RailProcessRow(name: "Collecting processes", value: "")
                }
                ForEach(Array(processesStore.snapshot.entries.prefix(coordinator.cpuProcessCount).enumerated()), id: \.element.id) { index, process in
                    RailProcessRow(
                        name: processNames[index],
                        value: UnitsFormatter.format(process.cpuPercent, unit: .percent)
                    )
                }
            }

            RailStatusNotes(messages: [
                processesStore.snapshot.statusMessage,
                gpuStore.snapshot.summary?.available == false ? gpuStore.snapshot.summary?.statusMessage : nil,
                fpsStore.snapshot.statusMessage,
                coordinator.historyStoreStatusMessage
            ])
        }
        .background(RailWindowReader(window: $hostWindow))
        .task(id: coordinator.compactCPUChartWindow.rawValue) {
            coordinator.refreshCPUCompactSurface(forceReload: true)
        }
        .onDisappear {
            paneController.closeIfActive(family: .cpu)
        }
    }

    private func coreName(_ metricID: MetricID) -> String {
        if case .cpuCorePercent(let index) = metricID {
            return "core \(index)"
        }
        return "core"
    }

    private func pin(_ target: DetachedMetricsPaneTarget) {
        if case .cpu(let chart) = target {
            coordinator.selectedCPUPaneChart = chart
        }
        if let hostWindow {
            paneController.pin(target, coordinator: coordinator, parentWindow: hostWindow)
        }
    }
}

struct RailMemoryScreen: View {
    let coordinator: AppCoordinator
    @ObservedObject var paneController: DetachedMetricsPaneController
    @ObservedObject var store: MemoryFeatureStore
    @State private var hostWindow: NSWindow?

    private var totalBytes: Double {
        max(1, store.wiredBytes + store.activeBytes + store.compressedBytes + store.freeBytes)
    }

    private var swapText: String {
        store.swapTotalBytes > 0
            ? "\(UnitsFormatter.format(store.swapUsedBytes, unit: .bytes)) of \(UnitsFormatter.format(store.swapTotalBytes, unit: .bytes))"
            : "none"
    }

    private var processNames: [String] {
        RailProcessNames.disambiguated(store.topProcesses.map { ($0.displayName, $0.pid) })
    }

    var body: some View {
        RailScreen(
            heading: "MEMORY  pressure \(RailFormat.percent(store.pressurePercent))  swap \(swapText)",
            windows: coordinator.visibleChartWindows,
            window: Binding(
                get: { coordinator.selectedMemoryHistoryWindow },
                set: { coordinator.selectedMemoryHistoryWindow = $0 }
            )
        ) {
            RailHistoryChart(
                refreshID: "\(coordinator.selectedMemoryHistoryWindow.rawValue)-\(coordinator.metricHistoryRevision / RailRefresh.historyQueryEveryBatches)-\(coordinator.chartSmoothingAlpha)",
                legend: [RailChartLegendItem(title: "memory pressure", color: RailTheme.accent)],
                accessibilityText: "Memory pressure over time",
                onExpand: {
                    coordinator.selectedMemoryPaneChart = .pressure
                    if let hostWindow {
                        paneController.pin(.memory(chart: .pressure), coordinator: coordinator, parentWindow: hostWindow)
                    }
                }
            ) {
                let window = coordinator.selectedMemoryHistoryWindow
                let samples = await coordinator.series(for: .memoryPressureLevel, window: window, maxPoints: 240)
                return PreparedTimeSeriesChartModel.fromMetricSamples(
                    samples: samples,
                    key: "memory.pressure",
                    label: "Memory pressure",
                    color: RailTheme.accent,
                    baseline: .fixed(0 ... 100),
                    window: window,
                    smoothingAlpha: coordinator.chartSmoothingAlpha,
                    sampleBudget: .compactChart
                )
            }

            VStack(spacing: 6) {
                RailMeterRow(title: "app", fraction: store.appBytes / totalBytes, value: UnitsFormatter.format(store.appBytes, unit: .bytes))
                RailMeterRow(title: "wired", fraction: store.wiredBytes / totalBytes, value: UnitsFormatter.format(store.wiredBytes, unit: .bytes))
                RailMeterRow(title: "compressed", fraction: store.compressedBytes / totalBytes, value: UnitsFormatter.format(store.compressedBytes, unit: .bytes))
                RailMeterRow(title: "cache", fraction: store.cacheBytes / totalBytes, value: UnitsFormatter.format(store.cacheBytes, unit: .bytes))
                RailMeterRow(title: "free", fraction: store.freeBytes / totalBytes, value: UnitsFormatter.format(store.freeBytes, unit: .bytes))
            }

            RailKeyValueRow(
                title: "Paging in / out",
                value: "\(RailFormat.rate(store.pageInsBytesPerSecond, unit: coordinator.throughputUnit)) / \(RailFormat.rate(store.pageOutsBytesPerSecond, unit: coordinator.throughputUnit))"
            )

            RailSectionLabel(title: "PROCESSES")
            VStack(spacing: 0) {
                if store.topProcesses.isEmpty {
                    RailProcessRow(name: "Collecting processes", value: "")
                }
                ForEach(Array(store.topProcesses.prefix(coordinator.memoryProcessCount).enumerated()), id: \.element.id) { index, process in
                    RailProcessRow(
                        name: processNames[index],
                        value: UnitsFormatter.format(process.residentBytes, unit: .bytes)
                    )
                }
            }

            RailStatusNotes(messages: [
                store.processesStatusMessage,
                coordinator.historyStoreStatusMessage ?? coordinator.memoryHistoryStoreStatusMessage
            ])
        }
        .background(RailWindowReader(window: $hostWindow))
        .onDisappear {
            paneController.closeIfActive(family: .memory)
        }
    }
}

struct RailNetworkScreen: View {
    let coordinator: AppCoordinator
    @ObservedObject var store: NetworkFeatureStore

    private func rate(_ value: Double) -> String {
        RailFormat.rate(value, unit: coordinator.throughputUnit)
    }

    /// The primary interface, then any others carrying traffic.
    private var interfaces: [NetworkInterfaceRate] {
        let rates = store.interfaceRates
        let candidates = Array(rates.prefix(1)) + rates.filter { $0.totalBytesPerSecond > 0 }
        var seen = Set<String>()
        return Array(candidates.filter { seen.insert($0.interface).inserted }.prefix(8))
    }

    private var peakText: String? {
        let peak = (store.inboundSamples + store.outboundSamples).map(\.value).max() ?? 0
        return peak > 0 ? "peak \(rate(peak))" : nil
    }

    var body: some View {
        RailScreen(
            heading: "NETWORK  down \(rate(store.inboundBytesPerSecond))  up \(rate(store.outboundBytesPerSecond))",
            windows: coordinator.visibleChartWindows,
            window: Binding(
                get: { coordinator.networkChartWindow },
                set: { coordinator.networkChartWindow = $0 }
            )
        ) {
            RailChart(
                model: RailChartModels.lines(
                    [
                        (key: "network.in", label: "Down", color: RailTheme.accent, samples: store.inboundSamples),
                        (key: "network.out", label: "Up", color: RailTheme.secondarySeries, samples: store.outboundSamples)
                    ],
                    window: store.chartWindow,
                    smoothingAlpha: coordinator.chartSmoothingAlpha
                ),
                legend: [
                    RailChartLegendItem(title: "down", color: RailTheme.accent),
                    RailChartLegendItem(title: "up", color: RailTheme.secondarySeries)
                ],
                trailingNote: peakText,
                accessibilityText: "Network speed over time"
            )

            VStack(spacing: 0) {
                RailKeyValueRow(title: "Active", value: store.context.activeInterface)
                if let ssid = store.context.ssid {
                    RailKeyValueRow(title: "Wi-Fi", value: ssid)
                }
                RailKeyValueRow(title: "Local IP", value: store.context.primaryPrivateIP ?? "--")
                RailKeyValueRow(
                    title: "Tunnels (VPN or system)",
                    value: store.context.vpnConnected ? store.context.vpnInterfaceNames.joined(separator: ", ") : "none"
                )
            }

            if !interfaces.isEmpty {
                RailSectionLabel(title: "INTERFACES")
                VStack(spacing: 0) {
                    ForEach(interfaces) { interface in
                        HStack {
                            Text(Self.interfaceTitle(interface.interface))
                            Text(interface.interface)
                                .foregroundStyle(RailTheme.muted)
                            Spacer(minLength: 12)
                            Text("↓ \(rate(interface.inboundBytesPerSecond))")
                                .foregroundStyle(RailTheme.muted)
                            Text("↑ \(rate(interface.outboundBytesPerSecond))")
                                .foregroundStyle(RailTheme.muted)
                                .frame(minWidth: 100, alignment: .trailing)
                        }
                        .font(RailTheme.font(13))
                        .frame(minHeight: 27)
                    }
                }
            }
        }
        .task(id: coordinator.networkChartWindow.rawValue) {
            coordinator.refreshNetworkSurface()
        }
    }

    private static func interfaceTitle(_ interface: String) -> String {
        if interface.hasPrefix("en") { return "Wi-Fi / Ethernet" }
        if interface.hasPrefix("utun") { return "Tunnel" }
        if interface.hasPrefix("bridge") { return "Bridge" }
        if interface.hasPrefix("awdl") { return "Apple Direct Link" }
        if interface.hasPrefix("llw") { return "Low-Latency Wi-Fi" }
        if interface.hasPrefix("anpi") { return "Thunderbolt / USB" }
        return "Network"
    }
}

struct RailDiskScreen: View {
    let coordinator: AppCoordinator
    @ObservedObject var store: DiskFeatureStore

    private func rate(_ value: Double) -> String {
        RailFormat.rate(value, unit: coordinator.throughputUnit)
    }

    private var hasSplit: Bool {
        !store.readSamples.isEmpty || !store.writeSamples.isEmpty
    }

    private var smartText: String {
        switch store.smartStatusCode {
        case 1:
            return "Verified"
        case -1:
            return "Failing"
        case 0:
            return "Not supported"
        default:
            return "Unknown"
        }
    }

    private var heading: String {
        let free = "DISK  \(UnitsFormatter.format(store.freeBytes, unit: .bytes)) free"
        return store.smartStatusCode == -1 ? "\(free)  drive failing" : free
    }

    private var chartModel: PreparedTimeSeriesChartModel {
        let series: [(key: String, label: String, color: Color, samples: [MetricSample])] = hasSplit
            ? [
                (key: "disk.read", label: "Read", color: RailTheme.accent, samples: store.readSamples),
                (key: "disk.write", label: "Write", color: RailTheme.secondarySeries, samples: store.writeSamples)
            ]
            : [(key: "disk.total", label: "Total", color: RailTheme.accent, samples: store.throughputSamples)]
        return RailChartModels.lines(series, window: store.chartWindow, smoothingAlpha: coordinator.chartSmoothingAlpha)
    }

    var body: some View {
        RailScreen(
            heading: heading,
            windows: coordinator.visibleChartWindows,
            window: Binding(
                get: { coordinator.diskChartWindow },
                set: { coordinator.diskChartWindow = $0 }
            )
        ) {
            RailChart(
                model: chartModel,
                legend: hasSplit
                    ? [
                        RailChartLegendItem(title: "read", color: RailTheme.accent),
                        RailChartLegendItem(title: "write", color: RailTheme.secondarySeries)
                    ]
                    : [RailChartLegendItem(title: "total", color: RailTheme.accent)],
                accessibilityText: "Disk activity over time"
            )

            VStack(spacing: 0) {
                RailKeyValueRow(title: "Free space", value: UnitsFormatter.format(store.freeBytes, unit: .bytes))
                RailKeyValueRow(title: "Read now", value: rate(store.readBytesPerSecond))
                RailKeyValueRow(title: "Write now", value: rate(store.writeBytesPerSecond))
                RailKeyValueRow(title: "Total now", value: rate(store.combinedBytesPerSecond))
                RailKeyValueRow(
                    title: "Drive health (SMART)",
                    value: smartText,
                    valueColor: store.smartStatusCode == -1 ? RailTheme.critical : RailTheme.text
                )
            }
        }
        .task(id: coordinator.diskChartWindow.rawValue) {
            coordinator.refreshDiskSurface()
        }
    }
}

struct RailBatteryScreen: View {
    let coordinator: AppCoordinator
    @ObservedObject var store: BatteryFeatureStore

    private var isOnBattery: Bool {
        coordinator.currentPowerSourceDescription == "Battery"
    }

    private var chartModel: PreparedTimeSeriesChartModel {
        RailChartModels.lines(
            [(key: "battery.charge", label: "Charge", color: RailTheme.accent, samples: store.chargeSamples)],
            window: store.chartWindow,
            smoothingAlpha: coordinator.chartSmoothingAlpha
        )
    }

    var body: some View {
        if coordinator.hasBatteryTelemetry() {
            RailScreen(
                heading: "BATTERY  \(RailFormat.percent(store.chargePercent))  \(store.isCharging ? "charging" : coordinator.currentPowerSourceDescription.lowercased())",
                windows: coordinator.visibleChartWindows,
                window: Binding(
                    get: { coordinator.batteryChartWindow },
                    set: { coordinator.batteryChartWindow = $0 }
                )
            ) {
                RailChart(
                    model: chartModel,
                    legend: [RailChartLegendItem(title: "charge", color: RailTheme.accent)],
                    accessibilityText: "Battery charge over time"
                )

                RailMeterRow(
                    title: "charge",
                    fraction: store.chargePercent / 100,
                    value: RailFormat.percent(store.chargePercent)
                )

                VStack(spacing: 0) {
                    RailKeyValueRow(title: "Power source", value: coordinator.currentPowerSourceDescription)
                    RailKeyValueRow(
                        title: "Time remaining",
                        value: isOnBattery
                            ? store.timeRemainingMinutes.map { UnitsFormatter.format($0, unit: .minutes) } ?? "--"
                            : "--"
                    )
                    RailKeyValueRow(
                        title: store.isCharging ? "Power in" : "Power use",
                        value: store.powerWatts.map { RailFormat.magnitude($0, unit: .watts, zeroBelow: 0.05) } ?? "--"
                    )
                    RailKeyValueRow(
                        title: "Current",
                        value: store.currentMilliamps.map { RailFormat.magnitude($0, unit: .milliamps, zeroBelow: 0.5) } ?? "--"
                    )
                    RailKeyValueRow(
                        title: "Health",
                        value: store.healthPercent.map { UnitsFormatter.format($0, unit: .percent) } ?? "--"
                    )
                    RailKeyValueRow(
                        title: "Cycle count",
                        value: store.cycleCount.map { String(format: "%.0f", $0) } ?? "--"
                    )
                }
            }
            .task(id: coordinator.batteryChartWindow.rawValue) {
                coordinator.refreshBatterySurface()
            }
        } else {
            RailScreen(heading: "BATTERY") {
                Text("This Mac doesn't report an internal battery.")
                    .font(RailTheme.font(13))
                    .foregroundStyle(RailTheme.muted)
            }
        }
    }
}

enum RailRefresh {
    /// Reload history charts about every 20 s at the default rate. A live chart
    /// doesn't need more, and each query flushes buffered history to disk.
    static let historyQueryEveryBatches: UInt64 = 10
}

struct RailStatusNotes: View {
    let messages: [String?]

    var body: some View {
        ForEach(Array(messages.compactMap { $0 }.enumerated()), id: \.offset) { _, message in
            Text(message)
                .font(RailTheme.font(11))
                .foregroundStyle(RailTheme.muted)
        }
    }
}

/// Finds the hosting window, which detached chart panes attach to.
struct RailWindowReader: View {
    @Binding var window: NSWindow?

    var body: some View {
        PopoverWindowAccessor { resolved in
            if window !== resolved {
                window = resolved
            }
        }
    }
}
