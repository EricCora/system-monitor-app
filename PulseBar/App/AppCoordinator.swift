import Combine
import Foundation
import AppKit
import PulseBarCore
import ServiceManagement
import SwiftUI

struct NetworkInterfaceRate: Identifiable {
    let interface: String
    let inboundBytesPerSecond: Double
    let outboundBytesPerSecond: Double

    var id: String { interface }
    var totalBytesPerSecond: Double { inboundBytesPerSecond + outboundBytesPerSecond }
}

private struct DirectTemperatureRuntimeState {
    var reading: PowermetricsTemperatureReading
    var sampledAt: Date
    var lastErrorMessage: String?
}

struct AppLifecycleRelaunchCommand {
    let executableURL: URL
    let arguments: [String]

    static func bundle(processID: Int32, bundleURL: URL) -> AppLifecycleRelaunchCommand {
        AppLifecycleRelaunchCommand(
            executableURL: URL(fileURLWithPath: "/usr/bin/nohup"),
            arguments: [
                "/bin/sh",
                "-c",
                "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.1; done; exec /usr/bin/open -n \"$2\"",
                "pulsebar-restart",
                "\(processID)",
                bundleURL.path
            ]
        )
    }

    static func executable(
        processID: Int32,
        executablePath: String,
        arguments executableArguments: [String],
        currentDirectoryURL: URL
    ) -> AppLifecycleRelaunchCommand {
        let resolvedExecutablePath: String
        if executablePath.hasPrefix("/") {
            resolvedExecutablePath = URL(fileURLWithPath: executablePath).standardizedFileURL.path
        } else {
            resolvedExecutablePath = currentDirectoryURL
                .appendingPathComponent(executablePath)
                .standardizedFileURL
                .path
        }

        return AppLifecycleRelaunchCommand(
            executableURL: URL(fileURLWithPath: "/usr/bin/nohup"),
            arguments: [
                "/bin/sh",
                "-c",
                "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.1; done; shift; exec \"$@\"",
                "pulsebar-restart",
                "\(processID)",
                resolvedExecutablePath
            ] + executableArguments
        )
    }
}

private struct TestFanTelemetryDataSource: FanTelemetryDataSource {
    func readFans(at timestamp: Date) -> AppFanTelemetrySample {
        AppFanTelemetrySample(
            channels: [],
            fanCount: 0,
            hasFanHardware: false,
            diagnostic: SensorSourceDiagnostic(
                source: "smc",
                healthy: true,
                message: "Fan probe skipped in tests",
                collectedAt: timestamp
            )
        )
    }
}

@MainActor
final class AppCoordinator: ObservableObject {
    private let store: TimeSeriesStore
    private let alertEngine: AlertEngine
    private let samplingEngine: SamplingEngine
    private let isAppBundleRuntime: Bool
    private let isRunningTests: Bool
    private let temperatureCoordinator: TemperatureCoordinator
    private let temperatureHistoryStore: TemperatureHistoryStore
    private let memoryHistoryStore: MemoryHistoryStore
    private let metricHistoryStore: MetricHistoryStore
    private let metricPersistence: @Sendable ([MetricSample], Date) async -> Void
    private let processMemoryProvider: ProcessMemoryProvider
    private let processCPUProvider: ProcessCPUProvider
    private let gpuStatsProvider: GPUStatsProvider
    private let fpsProvider: FPSProvider
    private let diskProvider: DiskProvider
    private let directTemperatureDataSource: any TemperatureDataSource
    private let fanTelemetryDataSource: any FanTelemetryDataSource
    private let helperReachabilityProbe: @Sendable () async -> Bool
    private let alertDeliveryCenter: AlertDeliveryCenter
    private let powerSourceMonitor = PowerSourceMonitor()
    private let networkContextResolver = NetworkContextResolver()
    private let settingsController: SettingsController
    private let telemetryStore: TelemetryStore
    private let temperaturePaneModel: TemperaturePaneModel
    let performanceDiagnosticsStore: PerformanceDiagnosticsStore
    let dashboardStatusStore: DashboardStatusStore
    let cpuUsageSurfaceStore: CPUUsageSurfaceStore
    let cpuLoadSurfaceStore: CPULoadSurfaceStore
    let cpuProcessesSurfaceStore: CPUProcessesSurfaceStore
    let cpuGPUSurfaceStore: CPUGPUSurfaceStore
    let cpuFPSSurfaceStore: CPUFPSSurfaceStore
    let memoryFeatureStore: MemoryFeatureStore
    let batteryFeatureStore: BatteryFeatureStore
    let networkFeatureStore: NetworkFeatureStore
    let diskFeatureStore: DiskFeatureStore
    let temperatureFeatureStore: TemperatureFeatureStore
    let menuBarSummaryStore: MenuBarSummaryStore

    private var cancellables = Set<AnyCancellable>()
    private var quickPanelVisible = false
    private var dashboardVisible: Bool { quickPanelVisible || isFullWindowOnScreen }
    private var cpuProcessPollingTask: Task<Void, Never>?
    private var memoryProcessPollingTask: Task<Void, Never>?
    private var fpsStatusPollingTask: Task<Void, Never>?
    private var privilegedTemperatureRefreshTask: Task<Void, Never>?
    private var startupTask: Task<Void, Never>?
    private var fullWindowController: NSWindowController?
    private var fullWindowObservers: [NSObjectProtocol] = []
    private var privilegedTemperaturePausedUntilRetry = false
    private var directTemperatureRuntimeState: DirectTemperatureRuntimeState?
    @Published private var appLifecycleTransitionInProgress = false

    @Published var launchAtLoginStatusMessage: String?
    @Published private(set) var dashboardSection: DashboardSection = .overview
    /// False while the full window is closed, minimized or fully covered.
    @Published private(set) var isFullWindowOnScreen = false
    @Published private(set) var temperatureCompareSelectionRevision = 0

    init(
        defaults: UserDefaults = .standard,
        privilegedTemperatureDataSource: PrivilegedHelperTemperatureDataSource = PrivilegedHelperTemperatureDataSource(),
        directTemperatureDataSource: any TemperatureDataSource = IOHIDTemperatureDataSource(),
        fanTelemetryDataSource: any FanTelemetryDataSource = AppleSMCFanTelemetryDataSource(),
        helperReachabilityProbe: (@Sendable () async -> Bool)? = nil,
        metricHistoryDatabaseURL: URL? = nil,
        memoryHistoryDatabaseURL: URL? = nil,
        temperatureHistoryDatabaseURL: URL? = nil,
        metricPersistence: (@Sendable ([MetricSample], Date) async -> Void)? = nil
    ) {
        isAppBundleRuntime = Bundle.main.bundleURL.pathExtension == "app"
        isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let alertDeliveryCenter = AlertDeliveryCenter(isAppBundleRuntime: Bundle.main.bundleURL.pathExtension == "app")
        self.alertDeliveryCenter = alertDeliveryCenter

        let settingsController = SettingsController(defaults: defaults)
        self.settingsController = settingsController
        telemetryStore = TelemetryStore()
        temperaturePaneModel = TemperaturePaneModel(defaults: defaults)
        performanceDiagnosticsStore = PerformanceDiagnosticsStore()
        dashboardStatusStore = DashboardStatusStore()
        cpuUsageSurfaceStore = CPUUsageSurfaceStore()
        cpuLoadSurfaceStore = CPULoadSurfaceStore()
        cpuProcessesSurfaceStore = CPUProcessesSurfaceStore()
        cpuGPUSurfaceStore = CPUGPUSurfaceStore()
        cpuFPSSurfaceStore = CPUFPSSurfaceStore()
        memoryFeatureStore = MemoryFeatureStore()
        batteryFeatureStore = BatteryFeatureStore()
        networkFeatureStore = NetworkFeatureStore()
        diskFeatureStore = DiskFeatureStore()
        temperatureFeatureStore = TemperatureFeatureStore()
        menuBarSummaryStore = MenuBarSummaryStore()
        cpuUsageSurfaceStore.setRenderingActive(false)
        cpuLoadSurfaceStore.setRenderingActive(false)

        store = TimeSeriesStore(defaultCapacity: 7200)
        // Tests read the databases right after appending, so they write through.
        let historyFlushInterval: TimeInterval = isRunningTests ? 0 : 60
        let historyMaintenanceInterval: TimeInterval = isRunningTests ? 60 : HistoryStoreSQLite.runtimeMaintenanceInterval
        temperatureHistoryStore = TemperatureHistoryStore(
            databaseURL: temperatureHistoryDatabaseURL,
            writeFlushInterval: historyFlushInterval,
            maintenanceInterval: historyMaintenanceInterval
        )
        memoryHistoryStore = MemoryHistoryStore(
            databaseURL: memoryHistoryDatabaseURL,
            writeFlushInterval: historyFlushInterval,
            maintenanceInterval: historyMaintenanceInterval
        )
        let metricHistoryStore = MetricHistoryStore(
            databaseURL: metricHistoryDatabaseURL,
            writeFlushInterval: historyFlushInterval,
            maintenanceInterval: historyMaintenanceInterval
        )
        self.metricHistoryStore = metricHistoryStore
        self.metricPersistence = metricPersistence ?? { samples, now in
            await metricHistoryStore.append(samples: samples, now: now)
        }
        processMemoryProvider = ProcessMemoryProvider(
            maxEntries: 12,
            minCollectionInterval: 5
        )
        processCPUProvider = ProcessCPUProvider(
            maxEntries: 12,
            minCollectionInterval: 3
        )
        let gpuStatsProvider = GPUStatsProvider()
        self.gpuStatsProvider = gpuStatsProvider

        alertEngine = AlertEngine { title, body in
            _ = await alertDeliveryCenter.deliver(title: title, body: body)
        }

        let privilegedSource = privilegedTemperatureDataSource
        self.directTemperatureDataSource = directTemperatureDataSource
        if isRunningTests, type(of: fanTelemetryDataSource) == AppleSMCFanTelemetryDataSource.self {
            self.fanTelemetryDataSource = TestFanTelemetryDataSource()
        } else {
            self.fanTelemetryDataSource = fanTelemetryDataSource
        }
        self.helperReachabilityProbe = helperReachabilityProbe ?? {
            await privilegedSource.isHelperReachableWithoutLaunching()
        }
        let powermetricsProvider = PowermetricsProvider(
            dataSource: privilegedSource,
            minCollectionInterval: settingsController.globalSamplingInterval
        )
        temperatureCoordinator = TemperatureCoordinator(provider: powermetricsProvider)
        let fpsProvider = FPSProvider(liveCaptureEnabled: settingsController.liveCompositorFPSEnabled)
        self.fpsProvider = fpsProvider

        let diskProvider = DiskProvider()
        self.diskProvider = diskProvider

        let providers: [any MetricProvider] = [
            CPUProvider(),
            ThermalStateProvider(),
            BatteryProvider(),
            MemoryProvider(),
            NetworkProvider(),
            diskProvider,
            gpuStatsProvider,
            fpsProvider,
            powermetricsProvider
        ]

        samplingEngine = SamplingEngine(
            providers: providers,
            store: store,
            intervalSeconds: settingsController.globalSamplingInterval.clamped(to: 1...10)
        )

        bindServiceChanges()
        installSettingCallbacks()
        refreshMenuBarSummary()
        privilegedTemperaturePausedUntilRetry = settingsController.privilegedTemperatureEnabled

        startupTask = Task {
            await gpuStatsProvider.setOnSnapshotRead { [weak self] in
                Task { @MainActor [weak self] in
                    self?.performanceDiagnosticsStore.recordGPUSnapshotRead()
                }
            }
            await diskProvider.setOnFallbackInvocation { [weak self] in
                Task { @MainActor [weak self] in
                    self?.performanceDiagnosticsStore.recordDiskFallback()
                }
            }

            await samplingEngine.setOnBatch { [weak self] batch in
                await self?.handle(batch: batch)
            }

            telemetryStore.setHistoryStartupStatus(
                metric: await metricHistoryStartupMessage(),
                memory: await memoryHistoryStartupMessage(),
                temperature: await temperatureHistoryStartupMessage()
            )
            guard !Task.isCancelled else { return }

            await hydrateLatestSamplesFromPersistentHistory()
            hydrateLatestTemperatureSnapshot()
            // Load the configured rules before the first direct temperature
            // probe so startup samples participate in alert state tracking.
            await refreshAlertRules()
            await restorePrivilegedTemperatureStartupState()
            guard !Task.isCancelled else { return }
            telemetryStore.recentAlerts = alertDeliveryCenter.recentAlerts
            await alertDeliveryCenter.requestAuthorizationIfNeeded()
            await updateLaunchAtLogin(enabled: settingsController.launchAtLoginEnabled)
            telemetryStore.latestGPUSummary = await gpuStatsProvider.latestSnapshot()
            syncFeatureStoresFromLatestSamples()
            refreshMenuBarSummary()
            await refreshNetworkContext(forceReload: true)
            guard !isRunningTests else { return }
            await powerSourceMonitor.start { [weak self] source in
                await self?.handlePowerSourceChange(source)
            }
            guard !Task.isCancelled else { return }
            await samplingEngine.start()
            schedulePrivilegedTemperatureRefresh()
        }
    }

    var latestSamples: [MetricID: MetricSample] { telemetryStore.latestSamples }
    var latestSensorChannels: [SensorReading] { telemetryStore.latestSensorChannels }
    var latestTemperatureSensors: [TemperatureSensorReading] { telemetryStore.latestTemperatureSensors }
    var privilegedTemperatureStatusMessage: String? { telemetryStore.privilegedTemperatureStatusMessage }
    var privilegedTemperatureLastSuccessMessage: String? { telemetryStore.privilegedTemperatureLastSuccessMessage }
    var privilegedTemperatureHealthy: Bool { telemetryStore.privilegedTemperatureHealthy }
    var privilegedFanTelemetryHealthy: Bool { telemetryStore.privilegedFanTelemetryHealthy }
    var privilegedChannelsAvailable: [SensorChannelType] { telemetryStore.privilegedChannelsAvailable }
    var privilegedActiveSourceChain: [String] { telemetryStore.privilegedActiveSourceChain }
    var privilegedSourceDiagnostics: [SensorSourceDiagnostic] { telemetryStore.privilegedSourceDiagnostics }
    var fanParityGateBlocked: Bool { telemetryStore.fanParityGateBlocked }
    var fanParityGateMessage: String? { telemetryStore.fanParityGateMessage }
    var temperatureHistoryStoreStatusMessage: String? { telemetryStore.temperatureHistoryStoreStatusMessage }
    var memoryHistoryStoreStatusMessage: String? { telemetryStore.memoryHistoryStoreStatusMessage }
    var historyStoreStatusMessage: String? { telemetryStore.historyStoreStatusMessage }
    var memoryProcessesStatusMessage: String? { telemetryStore.memoryProcessesStatusMessage }
    var cpuProcessesStatusMessage: String? { telemetryStore.cpuProcessesStatusMessage }
    var currentPowerSourceDescription: String { telemetryStore.currentPowerSourceDescription }
    var topMemoryProcesses: [MemoryProcessEntry] { telemetryStore.topMemoryProcesses }
    var topCPUProcesses: [CPUProcessEntry] { telemetryStore.topCPUProcesses }
    var recentAlerts: [DeliveredAlert] { telemetryStore.recentAlerts }
    var latestGPUSummary: GPUSummarySnapshot? { telemetryStore.latestGPUSummary }
    var fpsStatusMessage: String? { telemetryStore.fpsStatusMessage }
    var recentProviderFailures: [ProviderFailure] { telemetryStore.recentProviderFailures }
    var sampleRevision: UInt64 { telemetryStore.sampleRevision }
    var metricHistoryRevision: UInt64 { telemetryStore.metricHistoryRevision }
    var memoryHistoryRevision: UInt64 { telemetryStore.memoryHistoryRevision }
    var temperatureHistoryRevision: UInt64 { telemetryStore.temperatureHistoryRevision }
    var isAppLifecycleTransitionInProgress: Bool { appLifecycleTransitionInProgress }

    var liveCompositorFPSEnabled: Bool {
        get { settingsController.liveCompositorFPSEnabled }
        set { settingsController.liveCompositorFPSEnabled = newValue }
    }

    func clearRecentAlerts() {
        alertDeliveryCenter.clearRecentAlerts()
        telemetryStore.recentAlerts = alertDeliveryCenter.recentAlerts
    }

    func quitApplication() {
        guard !appLifecycleTransitionInProgress else { return }
        appLifecycleTransitionInProgress = true
        NSApp.terminate(nil)
    }

    func restartApplication() {
        guard !appLifecycleTransitionInProgress else { return }
        appLifecycleTransitionInProgress = true
        if isAppBundleRuntime {
            relaunchBundleApplication()
            return
        }
        relaunchExecutableProcess()
    }

    var selectedTemperatureSensorID: String {
        get { temperaturePaneModel.selectedTemperatureSensorID }
        set { temperaturePaneModel.selectedTemperatureSensorID = newValue }
    }

    var selectedTemperatureHistoryWindow: ChartWindow {
        get { settingsController.selectedTemperatureHistoryWindow }
        set { settingsController.selectedTemperatureHistoryWindow = newValue }
    }

    var selectedMemoryHistoryWindow: ChartWindow {
        get { settingsController.selectedMemoryHistoryWindow }
        set { settingsController.selectedMemoryHistoryWindow = newValue }
    }

    var selectedCPUHistoryWindow: ChartWindow {
        get { settingsController.selectedCPUHistoryWindow }
        set { settingsController.selectedCPUHistoryWindow = newValue }
    }

    var compactCPUChartWindow: ChartWindow {
        get { settingsController.compactCPUChartWindow }
        set { settingsController.compactCPUChartWindow = newValue }
    }

    var batteryChartWindow: ChartWindow {
        get { settingsController.batteryChartWindow }
        set { settingsController.batteryChartWindow = newValue }
    }

    var networkChartWindow: ChartWindow {
        get { settingsController.networkChartWindow }
        set { settingsController.networkChartWindow = newValue }
    }

    var diskChartWindow: ChartWindow {
        get { settingsController.diskChartWindow }
        set { settingsController.diskChartWindow = newValue }
    }

    var visibleChartWindows: [ChartWindow] {
        get { settingsController.effectiveVisibleChartWindows }
        set { settingsController.visibleChartWindows = newValue }
    }

    var selectedMemoryPaneChart: MemoryPaneChart {
        get { settingsController.selectedMemoryPaneChart }
        set { settingsController.selectedMemoryPaneChart = newValue }
    }

    var chartMinorGridEnabled: Bool {
        get { settingsController.chartMinorGridEnabled }
        set {
            guard settingsController.chartMinorGridEnabled != newValue else { return }
            settingsController.chartMinorGridEnabled = newValue
            objectWillChange.send()
        }
    }

    var chartSmoothingAlpha: Double {
        get { settingsController.chartSmoothingAlpha }
        set {
            guard settingsController.chartSmoothingAlpha != newValue else { return }
            settingsController.chartSmoothingAlpha = newValue
            objectWillChange.send()
        }
    }

    var selectedCPUPaneChart: CPUPaneChart {
        get { settingsController.selectedCPUPaneChart }
        set { settingsController.selectedCPUPaneChart = newValue }
    }

    var hiddenTemperatureSensorIDs: [String] {
        get { temperaturePaneModel.hiddenTemperatureSensorIDs }
        set { temperaturePaneModel.hiddenTemperatureSensorIDs = newValue }
    }

    var comparedTemperatureSensorIDs: [String] {
        get { temperaturePaneModel.comparedTemperatureSensorIDs }
        set {
            let previous = temperaturePaneModel.comparedTemperatureSensorIDs
            temperaturePaneModel.comparedTemperatureSensorIDs = newValue
            temperaturePaneModel.reconcileComparedSensors(validIDs: Set(temperatureAggregateRows().map(\.id)))
            if temperaturePaneModel.comparedTemperatureSensorIDs != previous {
                temperatureCompareSelectionRevision += 1
            }
        }
    }

    var maxComparedTemperatureSensors: Int {
        TemperaturePaneModel.maxComparedTemperatureSensors
    }

    var globalSamplingInterval: Double {
        get { settingsController.globalSamplingInterval }
        set { settingsController.globalSamplingInterval = newValue }
    }

    var showCPUInMenu: Bool {
        get { settingsController.showCPUInMenu }
        set { settingsController.showCPUInMenu = newValue }
    }

    var showMemoryInMenu: Bool {
        get { settingsController.showMemoryInMenu }
        set { settingsController.showMemoryInMenu = newValue }
    }

    var showBatteryInMenu: Bool {
        get { settingsController.showBatteryInMenu }
        set { settingsController.showBatteryInMenu = newValue }
    }

    var showNetworkInMenu: Bool {
        get { settingsController.showNetworkInMenu }
        set { settingsController.showNetworkInMenu = newValue }
    }

    var showDiskInMenu: Bool {
        get { settingsController.showDiskInMenu }
        set { settingsController.showDiskInMenu = newValue }
    }

    var showTemperatureInMenu: Bool {
        get { settingsController.showTemperatureInMenu }
        set { settingsController.showTemperatureInMenu = newValue }
    }

    var throughputUnit: ThroughputDisplayUnit {
        get { settingsController.throughputUnit }
        set { settingsController.throughputUnit = newValue }
    }

    var chartAreaOpacity: Double {
        get { settingsController.chartAreaOpacity }
        set { settingsController.chartAreaOpacity = newValue }
    }

    var launchAtLoginEnabled: Bool {
        get { settingsController.launchAtLoginEnabled }
        set { settingsController.launchAtLoginEnabled = newValue }
    }

    var privilegedTemperatureEnabled: Bool {
        get { settingsController.privilegedTemperatureEnabled }
        set { settingsController.privilegedTemperatureEnabled = newValue }
    }

    var selectedProfileID: ProfileID {
        get { settingsController.selectedProfileID }
        set { settingsController.selectedProfileID = newValue }
    }

    var autoSwitchProfilesEnabled: Bool {
        get { settingsController.autoSwitchProfilesEnabled }
        set { settingsController.autoSwitchProfilesEnabled = newValue }
    }

    var autoSwitchACProfile: ProfileID {
        get { settingsController.autoSwitchACProfile }
        set { settingsController.autoSwitchACProfile = newValue }
    }

    var autoSwitchBatteryProfile: ProfileID {
        get { settingsController.autoSwitchBatteryProfile }
        set { settingsController.autoSwitchBatteryProfile = newValue }
    }

    var cpuAlertEnabled: Bool {
        get { settingsController.cpuAlertEnabled }
        set { settingsController.cpuAlertEnabled = newValue }
    }

    var cpuAlertThreshold: Double {
        get { settingsController.cpuAlertThreshold }
        set { settingsController.cpuAlertThreshold = newValue }
    }

    var cpuAlertDuration: Int {
        get { settingsController.cpuAlertDuration }
        set { settingsController.cpuAlertDuration = newValue }
    }

    var temperatureAlertEnabled: Bool {
        get { settingsController.temperatureAlertEnabled }
        set { settingsController.temperatureAlertEnabled = newValue }
    }

    var temperatureAlertThreshold: Double {
        get { settingsController.temperatureAlertThreshold }
        set { settingsController.temperatureAlertThreshold = newValue }
    }

    var temperatureAlertDuration: Int {
        get { settingsController.temperatureAlertDuration }
        set { settingsController.temperatureAlertDuration = newValue }
    }

    var memoryPressureAlertEnabled: Bool {
        get { settingsController.memoryPressureAlertEnabled }
        set { settingsController.memoryPressureAlertEnabled = newValue }
    }

    var memoryPressureAlertThreshold: Double {
        get { settingsController.memoryPressureAlertThreshold }
        set { settingsController.memoryPressureAlertThreshold = newValue }
    }

    var memoryPressureAlertDuration: Int {
        get { settingsController.memoryPressureAlertDuration }
        set { settingsController.memoryPressureAlertDuration = newValue }
    }

    var diskFreeAlertEnabled: Bool {
        get { settingsController.diskFreeAlertEnabled }
        set { settingsController.diskFreeAlertEnabled = newValue }
    }

    var diskFreeAlertThresholdBytes: Double {
        get { settingsController.diskFreeAlertThresholdBytes }
        set { settingsController.diskFreeAlertThresholdBytes = newValue }
    }

    var diskFreeAlertDuration: Int {
        get { settingsController.diskFreeAlertDuration }
        set { settingsController.diskFreeAlertDuration = newValue }
    }

    var cpuMenuLayout: MenuSectionLayout<CPUMenuSectionID> {
        get { settingsController.cpuMenuLayout }
        set { settingsController.cpuMenuLayout = newValue }
    }

    var memoryMenuLayout: MenuSectionLayout<MemoryMenuSectionID> {
        get { settingsController.memoryMenuLayout }
        set { settingsController.memoryMenuLayout = newValue }
    }

    var cpuProcessCount: Int {
        get { settingsController.cpuProcessCount }
        set { settingsController.cpuProcessCount = newValue }
    }

    var memoryProcessCount: Int {
        get { settingsController.memoryProcessCount }
        set { settingsController.memoryProcessCount = newValue }
    }

    var dashboardLayout: DashboardLayoutMode {
        get { settingsController.dashboardLayout }
        set { settingsController.dashboardLayout = newValue }
    }

    var dashboardDensity: DashboardDensityMode {
        get { settingsController.dashboardDensity }
        set { settingsController.dashboardDensity = newValue }
    }

    var dashboardCardSize: DashboardCardSizeMode {
        get { settingsController.dashboardCardSize }
        set { settingsController.dashboardCardSize = newValue }
    }

    var dashboardCardOrder: [DashboardCardID] {
        get { settingsController.dashboardCardOrder }
        set { settingsController.dashboardCardOrder = newValue }
    }

    var dashboardCardVisibility: [DashboardCardID: Bool] {
        get { settingsController.dashboardCardVisibility }
        set { settingsController.dashboardCardVisibility = newValue }
    }

    var visibleDashboardCards: [DashboardCardID] {
        let visible = dashboardCardOrder.filter { dashboardCardVisibility[$0] ?? true }
        return visible.isEmpty ? [.cpu] : visible
    }

    var menuBarDisplayMode: MenuBarDisplayMode {
        get { settingsController.menuBarDisplayMode }
        set { settingsController.menuBarDisplayMode = newValue }
    }

    var favoriteSensorIDs: [String] {
        get { settingsController.favoriteSensorIDs }
        set { settingsController.favoriteSensorIDs = newValue }
    }

    var sensorPresets: [SensorPreset] {
        get { settingsController.sensorPresets }
        set { settingsController.sensorPresets = newValue }
    }

    var selectedSensorPresetID: String? {
        get { settingsController.selectedSensorPresetID }
        set { settingsController.selectedSensorPresetID = newValue }
    }

    func menuBarMetricStyle(for metric: MenuBarMetricID) -> MenuBarMetricStyle {
        settingsController.menuBarMetricStyle(for: metric)
    }

    func setMenuBarMetricStyle(_ style: MenuBarMetricStyle, for metric: MenuBarMetricID) {
        settingsController.setMenuBarMetricStyle(style, for: metric)
    }

    func menuBarMetricColor(for metric: MenuBarMetricID) -> MenuBarMetricColor {
        settingsController.menuBarMetricColor(for: metric)
    }

    func setMenuBarMetricColor(_ color: MenuBarMetricColor, for metric: MenuBarMetricID) {
        settingsController.setMenuBarMetricColor(color, for: metric)
    }

    func moveDashboardCard(from index: Int, direction: Int) {
        settingsController.moveDashboardCard(from: index, direction: direction)
    }

    func moveDashboardCard(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        settingsController.moveDashboardCard(fromOffsets: offsets, toOffset: destination)
    }

    func setDashboardCard(_ card: DashboardCardID, isVisible: Bool) {
        settingsController.setDashboardCard(card, isVisible: isVisible)
    }

    func resetDashboardLayoutEditor() {
        settingsController.resetDashboardLayoutEditor()
    }

    func toggleFavoriteSensor(id: String) {
        settingsController.toggleFavoriteSensor(id: id)
        syncTemperatureFeatureStore()
    }

    func saveSensorPreset(name: String, sensorIDs: [String]) {
        settingsController.saveSensorPreset(name: name, sensorIDs: sensorIDs)
    }

    func deleteSensorPreset(id: String) {
        settingsController.deleteSensorPreset(id: id)
    }

    func series(for metricID: MetricID, window: ChartWindow, maxPoints: Int = 300) async -> [MetricSample] {
        if telemetryStore.historyStoreStatusMessage == nil {
            return await metricHistoryStore.samples(for: metricID, window: window, maxPoints: maxPoints)
        }
        let raw = await store.series(for: metricID, window: window)
        return Downsampler.downsample(raw, maxPoints: maxPoints, bucketSeconds: window.bucketSeconds)
    }

    func metricHistorySeries(
        for metricID: MetricID,
        window: ChartWindow,
        maxPoints: Int = 900
    ) async -> [MetricHistoryPoint] {
        await series(for: metricID, window: window, maxPoints: maxPoints).map {
            MetricHistoryPoint(
                timestamp: $0.timestamp,
                value: $0.value,
                unit: $0.unit
            )
        }
    }

    func temperatureHistorySeries(
        sensorID: String,
        channelType: SensorChannelType,
        window: ChartWindow,
        maxPoints: Int = 900
    ) async -> [TemperatureHistoryPoint] {
        await temperatureHistoryStore.series(
            sensorID: sensorID,
            channelType: channelType,
            window: window,
            maxPoints: maxPoints
        )
    }

    func memoryHistorySeries(
        window: ChartWindow,
        maxPoints: Int = 900
    ) async -> [MemoryHistoryPoint] {
        await memoryHistoryStore.series(window: window, maxPoints: maxPoints)
    }

    func cpuHistorySnapshot(
        window: ChartWindow,
        maxPoints: Int = 900
    ) async -> CPUHistorySnapshot {
        async let user = metricHistorySeries(for: .cpuUserPercent, window: window, maxPoints: maxPoints)
        async let system = metricHistorySeries(for: .cpuSystemPercent, window: window, maxPoints: maxPoints)
        async let idle = metricHistorySeries(for: .cpuIdlePercent, window: window, maxPoints: maxPoints)
        async let load1 = metricHistorySeries(for: .cpuLoadAverage1, window: window, maxPoints: maxPoints)
        async let load5 = metricHistorySeries(for: .cpuLoadAverage5, window: window, maxPoints: maxPoints)
        async let load15 = metricHistorySeries(for: .cpuLoadAverage15, window: window, maxPoints: maxPoints)
        async let gpuProcessor = metricHistorySeries(for: .gpuProcessorPercent, window: window, maxPoints: maxPoints)
        async let gpuMemory = metricHistorySeries(for: .gpuMemoryPercent, window: window, maxPoints: maxPoints)
        async let framesPerSecond = metricHistorySeries(for: .framesPerSecond, window: window, maxPoints: maxPoints)

        return await CPUHistorySnapshot(
            user: user,
            system: system,
            idle: idle,
            load1: load1,
            load5: load5,
            load15: load15,
            gpuProcessor: gpuProcessor,
            gpuMemory: gpuMemory,
            framesPerSecond: framesPerSecond
        )
    }

    func memoryHistorySnapshot(
        window: ChartWindow,
        maxPoints: Int = 900
    ) async -> MemoryHistorySnapshot {
        async let composition = memoryHistorySeries(window: window, maxPoints: maxPoints)
        async let pressure = metricHistorySeries(for: .memoryPressureLevel, window: window, maxPoints: maxPoints)
        async let swap = metricHistorySeries(for: .memorySwapUsedBytes, window: window, maxPoints: maxPoints)
        async let pageIns = metricHistorySeries(for: .memoryPageInsBytesPerSec, window: window, maxPoints: maxPoints)
        async let pageOuts = metricHistorySeries(for: .memoryPageOutsBytesPerSec, window: window, maxPoints: maxPoints)

        return await MemoryHistorySnapshot(
            composition: composition,
            pressure: pressure,
            swap: swap,
            pageIns: pageIns,
            pageOuts: pageOuts
        )
    }

    func visibleSensorChannels() -> [SensorReading] {
        temperaturePaneModel.visibleSensorChannels(from: telemetryStore.latestSensorChannels)
    }

    func temperatureAggregateRows() -> [TemperatureAggregateRow] {
        temperatureFeatureStore.groupedSensors.flatMap(\.aggregateRows)
    }

    func comparedTemperatureRows() -> [TemperatureAggregateRow] {
        temperaturePaneModel.comparedTemperatureRows(from: temperatureAggregateRows())
    }

    func temperatureAggregateRow(id: String) -> TemperatureAggregateRow? {
        temperatureAggregateRows().first { $0.id == id }
    }

    func temperatureAggregateHistorySeries(
        rowID: String,
        window: ChartWindow,
        maxPoints: Int = 900
    ) async -> [TemperatureHistoryPoint] {
        guard let row = temperatureAggregateRow(id: rowID) else { return [] }
        return await temperatureAggregateHistorySeries(
            row: row,
            window: window,
            maxPoints: maxPoints
        )
    }

    func temperatureAggregateHistorySeries(
        row: TemperatureAggregateRow,
        window: ChartWindow,
        maxPoints: Int = 900
    ) async -> [TemperatureHistoryPoint] {
        await temperatureHistoryStore.series(
            sensorID: row.id,
            channelType: .temperatureCelsius,
            window: window,
            maxPoints: maxPoints
        )
    }

    func fallbackTemperatureRows() -> [TemperatureSensorReading] {
        var rows: [TemperatureSensorReading] = []

        if let primary = telemetryStore.latestSamples[.temperaturePrimaryCelsius]?.value, primary.isFinite {
            rows.append(TemperatureSensorReading(name: "Primary", celsius: primary))
        }

        if let maximum = telemetryStore.latestSamples[.temperatureMaxCelsius]?.value, maximum.isFinite {
            rows.append(TemperatureSensorReading(name: "Maximum", celsius: maximum))
        }

        return rows
    }

    func selectedSensorReading(includeHidden: Bool = false) -> SensorReading? {
        temperaturePaneModel.selectedSensorReading(
            in: telemetryStore.latestSensorChannels,
            includeHidden: includeHidden
        )
    }

    func hideTemperatureSensor(sensorID: String) {
        let previousComparedIDs = temperaturePaneModel.comparedTemperatureSensorIDs
        temperaturePaneModel.hideSensor(sensorID, allSensors: telemetryStore.latestSensorChannels)
        if temperaturePaneModel.comparedTemperatureSensorIDs != previousComparedIDs {
            temperatureCompareSelectionRevision += 1
        } else {
            objectWillChange.send()
        }
        syncTemperatureFeatureStore()
    }

    func resetHiddenTemperatureSensors() {
        objectWillChange.send()
        temperaturePaneModel.resetHiddenSensors(allSensors: telemetryStore.latestSensorChannels)
        syncTemperatureFeatureStore()
    }

    func isTemperatureSensorHidden(sensorID: String) -> Bool {
        temperaturePaneModel.isHidden(sensorID: sensorID)
    }

    func isTemperatureSensorCompared(sensorID: String) -> Bool {
        temperaturePaneModel.isCompared(sensorID: sensorID)
    }

    func toggleComparedTemperatureSensor(sensorID: String) {
        let previous = temperaturePaneModel.comparedTemperatureSensorIDs
        temperaturePaneModel.toggleComparedSensor(sensorID, validIDs: Set(temperatureAggregateRows().map(\.id)))
        if temperaturePaneModel.comparedTemperatureSensorIDs != previous {
            temperatureCompareSelectionRevision += 1
        }
    }

    func clearComparedTemperatureSensors() {
        let previous = temperaturePaneModel.comparedTemperatureSensorIDs
        temperaturePaneModel.clearComparedSensors()
        if temperaturePaneModel.comparedTemperatureSensorIDs != previous {
            temperatureCompareSelectionRevision += 1
        }
    }

    func latestValue(for metricID: MetricID) -> MetricSample? {
        telemetryStore.latestValue(for: metricID)
    }

    func hasBatteryTelemetry() -> Bool {
        telemetryStore.hasBatteryTelemetry()
    }

    func latestCPUCores() -> [MetricSample] {
        telemetryStore.latestCPUCores()
    }

    func latestNetworkInterfaces() -> [NetworkInterfaceRate] {
        telemetryStore.latestNetworkInterfaces()
    }

    func latestThermalState() -> ThermalStateLevel {
        telemetryStore.latestThermalState()
    }

    func cpuSummarySnapshot() -> CPUSummarySnapshot {
        telemetryStore.cpuSummarySnapshot()
    }

    func setDashboardSection(_ section: DashboardSection) {
        guard dashboardSection != section else { return }
        dashboardSection = section
        fullWindowController?.window?.title = Self.fullWindowTitle(for: section)
        performanceDiagnosticsStore.updateSurfaceActivitySummary(surfaceActivitySummary)
    }

    func resetDashboardSectionForPresentation() {
        setDashboardSection(.overview)
    }

    func openDashboardDetails(for card: DashboardCardID) {
        setDashboardSection(card.detailSection)
    }

    func setDashboardVisible(_ visible: Bool) {
        quickPanelVisible = visible
        applySurfaceVisibility()
    }

    /// Keeps the full window's content off the SwiftUI graph while it can't be seen.
    func setFullWindowOnScreen(_ onScreen: Bool) {
        guard isFullWindowOnScreen != onScreen else { return }
        isFullWindowOnScreen = onScreen
        applySurfaceVisibility()
    }

    private func applySurfaceVisibility() {
        cpuUsageSurfaceStore.setRenderingActive(dashboardVisible)
        cpuLoadSurfaceStore.setRenderingActive(dashboardVisible)
        reevaluatePresentationSchedulers()
    }

    func refreshDashboardSurface() {
        Task {
            await refreshCPUCompactCharts(forceReload: false)
            await refreshBatteryCharts(forceReload: false)
            await refreshNetworkCharts(forceReload: false)
            await refreshDiskCharts(forceReload: false)
            await refreshNetworkContext(forceReload: false)
            syncTemperatureFeatureStore()
        }
    }

    func refreshCPUCompactSurface(forceReload: Bool = true) {
        Task { await refreshCPUCompactCharts(forceReload: forceReload) }
    }

    func refreshBatterySurface() {
        Task { await refreshBatteryCharts(forceReload: true) }
    }

    func refreshNetworkSurface() {
        Task { await refreshNetworkCharts(forceReload: true) }
    }

    func refreshDiskSurface() {
        Task { await refreshDiskCharts(forceReload: true) }
    }

    func dashboardSensorReadings() -> [SensorReading] {
        let allVisible = visibleSensorChannels()
        if let selectedSensorPresetID,
           let preset = sensorPresets.first(where: { $0.id == selectedSensorPresetID }) {
            let filtered = allVisible.filter { preset.sensorIDs.contains($0.id) }
            return filtered.isEmpty ? Array(allVisible.prefix(8)) : filtered
        }

        if !favoriteSensorIDs.isEmpty {
            let filtered = allVisible.filter { favoriteSensorIDs.contains($0.id) }
            return filtered.isEmpty ? Array(allVisible.prefix(8)) : filtered
        }

        return Array(allVisible.prefix(8))
    }

    func menuBarSparklineValues(for metric: MenuBarMetricID) -> [Double] {
        switch metric {
        case .cpu:
            return cpuUsageSurfaceStore.recentTotalValues(limit: 24)
        case .memory:
            return Array(memoryFeatureStore.usedSamples.suffix(24)).map(\.value)
        case .battery:
            return Array(batteryFeatureStore.chargeSamples.suffix(24)).map(\.value)
        case .network:
            let inbound = Array(networkFeatureStore.inboundSamples.suffix(24)).map(\.value)
            let outbound = Array(networkFeatureStore.outboundSamples.suffix(24)).map(\.value)
            let count = max(inbound.count, outbound.count)
            guard count > 0 else { return [] }
            return (0..<count).map { index in
                let inboundValue = index < inbound.count ? inbound[index] : 0
                let outboundValue = index < outbound.count ? outbound[index] : 0
                return inboundValue + outboundValue
            }
        case .disk:
            return Array(diskFeatureStore.throughputSamples.suffix(24)).map(\.value)
        case .temperature:
            return Array(temperatureFeatureStore.primarySamples.suffix(24)).map(\.value)
        }
    }

    func railRows() -> [RailMetricRow] {
        RailRowsBuilder.rows(
            latestSamples: latestSamples,
            thermalState: latestThermalState(),
            throughputUnit: throughputUnit
        )
    }

    func menuBarSummarySnapshot() -> MenuBarSummarySnapshot {
        let thermalState = latestThermalState()
        let chips = MenuBarMetricID.allCases
            .filter(isMenuBarMetricEnabled)
            .map { metric -> MenuBarChipModel in
                let style = menuBarMetricStyle(for: metric)
                return MenuBarChipModel(
                    metric: metric,
                    style: style,
                    color: menuBarMetricColor(for: metric),
                    valueText: MenuBarMetricSummaryFormatter.valueText(
                        for: metric,
                        latestSamples: latestSamples,
                        thermalState: thermalState,
                        throughputUnit: throughputUnit
                    ),
                    fullText: MenuBarMetricSummaryFormatter.text(
                        for: metric,
                        latestSamples: latestSamples,
                        thermalState: thermalState,
                        throughputUnit: throughputUnit
                    ),
                    batteryTimeText: MenuBarMetricSummaryFormatter.batteryTimeText(latestSamples: latestSamples),
                    sparklineValues: style.usesSparkline ? menuBarSparklineValues(for: metric) : []
                )
            }
        return MenuBarSummarySnapshot(chips: chips, displayMode: menuBarDisplayMode)
    }

    private func isMenuBarMetricEnabled(_ metric: MenuBarMetricID) -> Bool {
        switch metric {
        case .cpu:
            return showCPUInMenu
        case .memory:
            return showMemoryInMenu
        case .battery:
            return showBatteryInMenu
        case .network:
            return showNetworkInMenu
        case .disk:
            return showDiskInMenu
        case .temperature:
            return showTemperatureInMenu
        }
    }

    private func refreshMenuBarSummary() {
        menuBarSummaryStore.update(menuBarSummarySnapshot())
    }

    func retryPrivilegedTemperatureNow() {
        Task {
            directTemperatureRuntimeState = nil
            privilegedTemperaturePausedUntilRetry = false
            await temperatureCoordinator.setPrivilegedEnabled(settingsController.privilegedTemperatureEnabled)
            await temperatureCoordinator.requestImmediateRetry()
            let samples = await temperatureCoordinator.probeNow()
            await applyImmediatePrivilegedSamples(samples)
            await refreshPrivilegedTemperatureStatus()
        }
    }

    /// Saves buffered state on quit. Callers should bound the wait.
    func prepareForTermination() async {
        settingsController.flushLatestTemperatureSnapshot()
        await shutdown()
        await metricHistoryStore.close()
        await memoryHistoryStore.close()
        await temperatureHistoryStore.close()
    }

    func shutdown() async {
        startupTask?.cancel()
        startupTask = nil
        privilegedTemperatureRefreshTask?.cancel()
        privilegedTemperatureRefreshTask = nil
        cpuProcessPollingTask?.cancel()
        cpuProcessPollingTask = nil
        memoryProcessPollingTask?.cancel()
        memoryProcessPollingTask = nil
        fpsStatusPollingTask?.cancel()
        fpsStatusPollingTask = nil
        await samplingEngine.stop()
        await powerSourceMonitor.stop()
    }

    var hasLiveFullWindow: Bool { fullWindowController != nil }

    func showFullSettingsWindow() {
        showFullWindow(section: .settings)
    }

    func showFullWindow(section: DashboardSection) {
        setDashboardSection(section)

        if fullWindowController == nil {
            let hostingController = NSHostingController(
                rootView: RailWindowView(coordinator: self, diagnosticsStore: performanceDiagnosticsStore)
            )
            let window = NSWindow(contentViewController: hostingController)
            window.title = Self.fullWindowTitle(for: section)
            window.setContentSize(NSSize(width: 960, height: 680))
            window.minSize = NSSize(width: 860, height: 600)
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.isReleasedWhenClosed = false
            window.center()
            fullWindowController = NSWindowController(window: window)

            let center = NotificationCenter.default
            fullWindowObservers = [
                center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.releaseFullWindow()
                        }
                    }
                },
                center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self, weak window] _ in
                    MainActor.assumeIsolated {
                        guard let window else { return }
                        self?.setFullWindowOnScreen(window.occlusionState.contains(.visible))
                    }
                }
            ]
        }

        setFullWindowOnScreen(true)
        fullWindowController?.showWindow(nil)
        fullWindowController?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private static func fullWindowTitle(for section: DashboardSection) -> String {
        section == .settings ? "PulseBar Settings" : "PulseBar"
    }

    /// A closed window's hosting view would otherwise keep observing the
    /// coordinator and re-rendering on every sample.
    private func releaseFullWindow() {
        fullWindowObservers.forEach { NotificationCenter.default.removeObserver($0) }
        fullWindowObservers = []
        setFullWindowOnScreen(false)
        fullWindowController?.window?.contentViewController = nil
        fullWindowController = nil
        resetDashboardSectionForPresentation()
    }

    private func bindServiceChanges() {
        settingsController.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
                // `objectWillChange` fires before the new value is stored.
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.refreshMenuBarSummary()
                    }
                }
            }
            .store(in: &cancellables)
    }

    private func installSettingCallbacks() {
        settingsController.onSamplingIntervalChanged = { [weak self] seconds in
            guard let self else { return }
            await self.samplingEngine.updateInterval(seconds: seconds)
        }

        settingsController.onLiveFPSChanged = { [weak self] enabled in
            guard let self else { return }
            await self.fpsProvider.setLiveCaptureEnabled(enabled)
            await MainActor.run {
                self.telemetryStore.fpsStatusMessage = nil
                self.cpuFPSSurfaceStore.update(
                    framesPerSecond: self.telemetryStore.latestSamples[.framesPerSecond]?.value,
                    status: nil
                )
            }
            await self.refreshFPSStatus()
        }

        settingsController.onPrivilegedTemperatureToggle = { [weak self] enabled in
            guard let self else { return }
            await MainActor.run {
                self.directTemperatureRuntimeState = nil
                self.privilegedTemperaturePausedUntilRetry = false
            }
            await self.temperatureCoordinator.setPrivilegedEnabled(enabled)
            if enabled {
                let samples = await self.temperatureCoordinator.probeNow()
                await self.applyImmediatePrivilegedSamples(samples)
            } else {
                await MainActor.run {
                    self.settingsController.clearLatestTemperatureSnapshot()
                    self.temperaturePaneModel.reconcileVisibleSensors([])
                    self.telemetryStore.clearTemperatureTelemetry(
                        statusMessage: "Privileged mode off (standard thermal state only)."
                    )
                    self.syncTemperatureFeatureStore()
                }
            }
            await self.refreshPrivilegedTemperatureStatus()
        }

        settingsController.onAlertSettingsChanged = { [weak self] in
            await self?.refreshAlertRules()
        }

        settingsController.onLaunchAtLoginChanged = { [weak self] enabled in
            await self?.updateLaunchAtLogin(enabled: enabled)
        }
    }

    private func handle(batch: SamplingBatch) async {
        let start = ContinuousClock.now
        if batch.samples.contains(where: isGPUSample) {
            telemetryStore.latestGPUSummary = await gpuStatsProvider.latestSnapshot()
        }

        telemetryStore.apply(batch: batch, recentAlerts: alertDeliveryCenter.recentAlerts)
        syncFeatureStoresFromLatestSamples()
        applyVisibleSurfaceUpdates(from: batch)

        // Surface stores update their own views. The menu bar has its own store,
        // and coordinator observers only exist while a surface is on screen.
        refreshMenuBarSummary()
        if dashboardVisible {
            objectWillChange.send()
        }

        // Everything below can be slow, so it must not delay the values above.
        await alertEngine.process(samples: batch.samples)
        telemetryStore.recentAlerts = alertDeliveryCenter.recentAlerts

        if !batch.samples.isEmpty {
            await metricPersistence(batch.samples, batch.timestamp)
        }

        if batch.samples.contains(where: isMemorySample) {
            await appendMemoryHistoryPointIfAvailable(at: batch.timestamp)
        }
        await refreshHistoryStatus()
        await refreshNetworkContext(forceReload: false)

        if batch.samples.contains(where: isPrivilegedTemperatureMetric) {
            schedulePrivilegedTemperatureRefresh()
        }

        let elapsed = start.duration(to: ContinuousClock.now)
        performanceDiagnosticsStore.recordBatchHandler(milliseconds: durationMilliseconds(elapsed))
    }

    private func applyImmediatePrivilegedSamples(_ samples: [MetricSample]) async {
        guard !samples.isEmpty else { return }
        await handle(batch: SamplingBatch(timestamp: samples.first?.timestamp ?? Date(), samples: samples, failures: []))
    }

    private func hydrateLatestTemperatureSnapshot() {
        guard let snapshot = settingsController.loadLatestTemperatureSnapshot() else {
            return
        }

        let statusMessage = "Showing last known temperature snapshot from \(snapshot.capturedAt.formatted(date: .omitted, time: .standard))."
        telemetryStore.hydrateTemperatureTelemetry(from: snapshot, statusMessage: statusMessage)
        temperaturePaneModel.reconcileVisibleSensors(snapshot.channels)
        syncTemperatureFeatureStore()
    }

    private func restorePrivilegedTemperatureStartupState() async {
        guard settingsController.privilegedTemperatureEnabled else {
            directTemperatureRuntimeState = nil
            privilegedTemperaturePausedUntilRetry = false
            await temperatureCoordinator.setPrivilegedEnabled(false)
            telemetryStore.clearTemperatureTelemetry(statusMessage: "Privileged mode off (standard thermal state only).")
            settingsController.clearLatestTemperatureSnapshot()
            syncTemperatureFeatureStore()
            return
        }

        if await attemptDirectTemperatureProbe() {
            await refreshPrivilegedTemperatureStatus()
            return
        }

        let helperReachable = await helperReachabilityProbe()
        directTemperatureRuntimeState = nil
        privilegedTemperaturePausedUntilRetry = !helperReachable
        await temperatureCoordinator.setPrivilegedEnabled(helperReachable)

        if helperReachable {
            let samples = await temperatureCoordinator.probeNow()
            await applyImmediatePrivilegedSamples(samples)
        }

        await refreshPrivilegedTemperatureStatus()
    }

    private func attemptDirectTemperatureProbe() async -> Bool {
        let sampledAt = Date()

        do {
            let reading = try await directTemperatureDataSource.readTemperatures()
            let fanSample = fanTelemetryDataSource.readFans(at: sampledAt)
            let normalizedReading = normalizedDirectTemperatureReading(
                from: reading,
                fanSample: fanSample,
                at: sampledAt
            )
            directTemperatureRuntimeState = DirectTemperatureRuntimeState(
                reading: normalizedReading,
                sampledAt: sampledAt,
                lastErrorMessage: nil
            )
            privilegedTemperaturePausedUntilRetry = false
            await publishTemperatureReading(
                normalizedReading,
                statusMessage: "Enhanced temperature mode active via Direct IOHID.",
                lastSuccessMessage: "Last successful enhanced sample: \(sampledAt.formatted(date: .omitted, time: .standard)).",
                healthy: true,
                capturedAt: sampledAt,
                fanHealthy: normalizedReading.fanTelemetryAvailable,
                channelsAvailable: SensorChannelType.allCases.filter {
                    Set(normalizedReading.channels.map(\.channelType)).contains($0)
                },
                activeSourceChain: normalizedReading.sourceChain,
                sourceDiagnostics: normalizedReading.sourceDiagnostics
            )
            await temperatureCoordinator.setPrivilegedEnabled(false)
            await applyTemperatureSamples(from: normalizedReading, at: sampledAt)
            return true
        } catch {
            if var directTemperatureRuntimeState {
                directTemperatureRuntimeState.lastErrorMessage = error.localizedDescription
                self.directTemperatureRuntimeState = directTemperatureRuntimeState
            }
            return false
        }
    }

    private func appendMemoryHistoryPointIfAvailable(at timestamp: Date) async {
        guard let appBytes = telemetryStore.latestSamples[.memoryAppBytes]?.value,
              let wiredBytes = telemetryStore.latestSamples[.memoryWiredBytes]?.value,
              let activeBytes = telemetryStore.latestSamples[.memoryActiveBytes]?.value,
              let compressedBytes = telemetryStore.latestSamples[.memoryCompressedBytes]?.value,
              let cacheBytes = telemetryStore.latestSamples[.memoryCacheBytes]?.value,
              let freeBytes = telemetryStore.latestSamples[.memoryFreeBytes]?.value,
              let pressurePercent = telemetryStore.latestSamples[.memoryPressureLevel]?.value else {
            return
        }

        let reportedTotal = telemetryStore.latestSamples[.memoryUsedBytes].map { $0.value + freeBytes } ?? 0
        let totalBytes = max(reportedTotal, Double(ProcessInfo.processInfo.physicalMemory))

        await memoryHistoryStore.append(
            point: MemoryHistoryPoint(
                timestamp: timestamp,
                appBytes: appBytes,
                wiredBytes: wiredBytes,
                activeBytes: activeBytes,
                compressedBytes: compressedBytes,
                cacheBytes: cacheBytes,
                freeBytes: freeBytes,
                totalBytes: totalBytes,
                pressurePercent: pressurePercent
            )
        )
        telemetryStore.recordMemoryHistoryAppend()
    }

    private func refreshMemoryProcesses(at date: Date) async {
        let entries = await processMemoryProvider.topProcesses(at: date)
        let status = await processMemoryProvider.statusMessage()
        telemetryStore.updateMemoryProcesses(entries, count: settingsController.memoryProcessCount, status: status)
        memoryFeatureStore.updateProcesses(entries: Array(entries.prefix(settingsController.memoryProcessCount)), status: telemetryStore.memoryProcessesStatusMessage)
        performanceDiagnosticsStore.recordMemoryProcessPoll(at: date)
    }

    private func refreshCPUProcesses(at date: Date) async {
        let entries = await processCPUProvider.topProcesses(at: date)
        let status = await processCPUProvider.statusMessage()
        telemetryStore.updateCPUProcesses(entries, count: settingsController.cpuProcessCount, status: status)
        cpuProcessesSurfaceStore.update(entries: Array(entries.prefix(settingsController.cpuProcessCount)), status: telemetryStore.cpuProcessesStatusMessage)
        batteryFeatureStore.updateEnergyContext(
            modeLabel: currentEnergyModeLabel,
            significantEnergyProcesses: Array(telemetryStore.topCPUProcesses.prefix(3))
        )
        performanceDiagnosticsStore.recordCPUProcessPoll(at: date)
    }

    private func refreshFPSStatus() async {
        let status = await fpsProvider.currentStatusMessage()
        telemetryStore.fpsStatusMessage = status
        cpuFPSSurfaceStore.update(
            framesPerSecond: telemetryStore.latestSamples[.framesPerSecond]?.value,
            status: status
        )
        performanceDiagnosticsStore.recordFPSStatusRefresh()
    }

    private func refreshAlertRules() async {
        await alertEngine.updateRules(settingsController.currentAlertRules())
    }

    private func refreshPrivilegedTemperatureStatus() async {
        performanceDiagnosticsStore.recordPrivilegedStatusRefresh()
        let status = await temperatureCoordinator.currentStatus()

        if let directTemperatureRuntimeState {
            let statusMessage: String
            if let lastErrorMessage = directTemperatureRuntimeState.lastErrorMessage,
               !lastErrorMessage.isEmpty {
                statusMessage = "Enhanced temperature mode active via Direct IOHID. Last probe issue: \(lastErrorMessage)."
            } else {
                statusMessage = "Enhanced temperature mode active via Direct IOHID."
            }
            telemetryStore.updateTemperatureTelemetryStatus(
                statusMessage: statusMessage,
                lastSuccessMessage: "Last successful enhanced sample: \(directTemperatureRuntimeState.sampledAt.formatted(date: .omitted, time: .standard)).",
                healthy: true
            )
            syncTemperatureFeatureStore()
            return
        }

        if settingsController.privilegedTemperatureEnabled && privilegedTemperaturePausedUntilRetry {
            telemetryStore.updateTemperatureTelemetryStatus(
                statusMessage: "Privileged mode is paused until you retry. Standard thermal state stays active so PulseBar does not ask for admin access on every launch."
                    + (telemetryStore.latestTemperatureCapturedAt.map {
                        " Showing last updated sensors from \($0.formatted(date: .omitted, time: .standard))."
                    } ?? ""),
                lastSuccessMessage: telemetryStore.privilegedTemperatureLastSuccessMessage,
                healthy: false
            )
            syncTemperatureFeatureStore()
            return
        }

        if !status.isEnabled {
            telemetryStore.clearTemperatureTelemetry(
                statusMessage: "Privileged mode off (standard thermal state only)."
            )
            return
        }

        let statusMessage: String
        let isHealthy: Bool

        if let error = status.lastErrorMessage {
            if error.localizedCaseInsensitiveContains("cancelled")
                || error.localizedCaseInsensitiveContains("canceled") {
                statusMessage = "Privileged mode blocked: administrator authorization was cancelled. PulseBar is using standard thermal state."
            } else if error.localizedCaseInsensitiveContains("launch failed") {
                statusMessage = "Privileged mode blocked: helper launch failed. Retry and confirm administrator approval."
            } else if error.localizedCaseInsensitiveContains("binary not found") {
                statusMessage = "Privileged mode blocked: helper binary not found. Build PulseBarPrivilegedHelper and retry."
            } else if error.localizedCaseInsensitiveContains("not available yet") {
                statusMessage = "Privileged mode is starting. Waiting for helper readiness."
            } else if error.localizedCaseInsensitiveContains("empty response") {
                statusMessage = "Privileged mode degraded: helper started but no data was returned. Retrying automatically."
            } else if error.localizedCaseInsensitiveContains("did not expose celsius temperature sensors") {
                statusMessage = "Privileged mode unavailable: this macOS powermetrics output has no Celsius sensors. PulseBar is using standard thermal state."
            } else if error.localizedCaseInsensitiveContains("did not become reachable") {
                statusMessage = "Privileged mode blocked: helper launch did not complete. Retry privileged sampling after confirming admin prompt approval."
            } else if error.localizedCaseInsensitiveContains("superuser")
                || error.localizedCaseInsensitiveContains("authorization")
                || error.localizedCaseInsensitiveContains("permission") {
                statusMessage = "Privileged mode blocked: admin authorization is required for privileged temperature sampling."
            } else if let retryDate = status.nextRetryAt {
                statusMessage = "Privileged mode degraded: \(error). Next retry \(retryDate.formatted(date: .omitted, time: .standard))."
            } else {
                statusMessage = "Privileged mode degraded: \(error)."
            }

            isHealthy = false
        } else if status.lastSuccessAt != nil {
            statusMessage = "Privileged mode active via \(status.sourceDescription)."
            isHealthy = true
        } else {
            statusMessage = "Privileged mode is starting. You may be prompted for administrator access."
            isHealthy = false
        }

        let lastSuccessMessage = status.lastSuccessAt.map {
            "Last successful privileged sample: \($0.formatted(date: .omitted, time: .standard))."
        }

        guard let latestReading = status.latestReading else {
            telemetryStore.updateTemperatureTelemetryStatus(
                statusMessage: statusMessage,
                lastSuccessMessage: telemetryStore.privilegedTemperatureLastSuccessMessage,
                healthy: false
            )
            syncTemperatureFeatureStore()
            return
        }

        await publishTemperatureReading(
            latestReading,
            statusMessage: statusMessage,
            lastSuccessMessage: lastSuccessMessage,
            healthy: isHealthy,
            capturedAt: status.lastSuccessAt ?? Date(),
            fanHealthy: status.fanTelemetryHealthy,
            channelsAvailable: status.channelsAvailable,
            activeSourceChain: status.activeSourceChain,
            sourceDiagnostics: status.sourceDiagnostics
        )
    }

    private func handlePowerSourceChange(_ source: PowerSourceState) async {
        telemetryStore.currentPowerSourceDescription = source.label
        syncFeatureStoresFromLatestSamples()
        await refreshNetworkContext(forceReload: true)

        // Power-source transitions are the most noticeable battery-telemetry changes,
        // so trigger an immediate sampling pass instead of waiting for the next timer tick.
        await samplingEngine.sampleNow()

        guard settingsController.autoSwitchProfilesEnabled else { return }

        let targetProfile: ProfileID?
        switch source {
        case .ac:
            targetProfile = settingsController.autoSwitchACProfile
        case .battery:
            targetProfile = settingsController.autoSwitchBatteryProfile
        case .unknown:
            targetProfile = nil
        }

        guard let targetProfile else { return }
        settingsController.applyAutoSwitchProfile(targetProfile)
    }

    private func syncFeatureStoresFromLatestSamples() {
        let cpuSummary = telemetryStore.cpuSummarySnapshot()
        dashboardStatusStore.update(
            currentPowerSourceDescription: telemetryStore.currentPowerSourceDescription,
            privilegedTemperatureStatusMessage: telemetryStore.privilegedTemperatureStatusMessage,
            privilegedTemperatureHealthy: telemetryStore.privilegedTemperatureHealthy,
            providerFailureCount: telemetryStore.recentProviderFailures.count
        )
        cpuUsageSurfaceStore.updateSummary(
            summary: cpuSummary,
            coreSamples: telemetryStore.latestCPUCores()
        )
        cpuLoadSurfaceStore.updateSummary(cpuSummary.loadAverages)
        cpuGPUSurfaceStore.update(summary: telemetryStore.latestGPUSummary)
        cpuFPSSurfaceStore.update(
            framesPerSecond: cpuSummary.framesPerSecond,
            status: telemetryStore.fpsStatusMessage
        )
        memoryFeatureStore.updateMetrics(from: telemetryStore.latestSamples)
        batteryFeatureStore.updateMetrics(from: telemetryStore.latestSamples)
        batteryFeatureStore.updateEnergyContext(
            modeLabel: currentEnergyModeLabel,
            significantEnergyProcesses: Array(telemetryStore.topCPUProcesses.prefix(3))
        )
        networkFeatureStore.updateMetrics(
            from: telemetryStore.latestSamples,
            interfaceRates: telemetryStore.latestNetworkInterfaces()
        )
        diskFeatureStore.updateMetrics(from: telemetryStore.latestSamples)
        syncTemperatureFeatureStore()
    }

    private func syncTemperatureFeatureStore() {
        temperatureFeatureStore.update(
            visibleSensors: temperaturePaneModel.visibleSensorChannels(from: telemetryStore.latestSensorChannels),
            privilegedTemperatureStatusMessage: telemetryStore.privilegedTemperatureStatusMessage,
            privilegedTemperatureLastSuccessMessage: telemetryStore.privilegedTemperatureLastSuccessMessage,
            privilegedTemperatureHealthy: telemetryStore.privilegedTemperatureHealthy,
            privilegedSourceDiagnostics: telemetryStore.privilegedSourceDiagnostics,
            fanParityGateBlocked: telemetryStore.fanParityGateBlocked,
            fanParityGateMessage: telemetryStore.fanParityGateMessage,
            temperatureHistoryStoreStatusMessage: telemetryStore.temperatureHistoryStoreStatusMessage,
            latestCapturedAt: telemetryStore.latestTemperatureCapturedAt,
            usingPersistedSnapshot: telemetryStore.usingPersistedTemperatureSnapshot
        )
        temperaturePaneModel.reconcileComparedSensors(validIDs: Set(temperatureAggregateRows().map(\.id)))
    }

    private func applyVisibleSurfaceUpdates(from batch: SamplingBatch) {
        let timestamp = batch.timestamp
        cpuUsageSurfaceStore.appendSamples(batch.samples, at: timestamp)
        cpuLoadSurfaceStore.appendSamples(batch.samples, at: timestamp)
        memoryFeatureStore.appendCompactSamples(batch.samples, at: timestamp)
        batteryFeatureStore.appendCompactSamples(batch.samples, at: timestamp)
        networkFeatureStore.appendCompactSamples(batch.samples, at: timestamp)
        diskFeatureStore.appendCompactSamples(batch.samples, at: timestamp)
        temperatureFeatureStore.appendCompactSamples(batch.samples, at: timestamp)
    }

    private func reevaluatePresentationSchedulers() {
        if needsCPUProcessPolling {
            startCPUProcessPollingIfNeeded()
        } else {
            cpuProcessPollingTask?.cancel()
            cpuProcessPollingTask = nil
        }

        if needsMemoryProcessPolling {
            startMemoryProcessPollingIfNeeded()
        } else {
            memoryProcessPollingTask?.cancel()
            memoryProcessPollingTask = nil
        }

        if needsFPSStatusRefresh {
            startFPSStatusPollingIfNeeded()
        } else {
            fpsStatusPollingTask?.cancel()
            fpsStatusPollingTask = nil
        }

        performanceDiagnosticsStore.updateSurfaceActivitySummary(surfaceActivitySummary)
    }

    private var needsCPUProcessPolling: Bool {
        dashboardVisible
    }

    private var needsMemoryProcessPolling: Bool {
        dashboardVisible
    }

    private var needsFPSStatusRefresh: Bool {
        dashboardVisible && settingsController.liveCompositorFPSEnabled
    }

    private func startCPUProcessPollingIfNeeded() {
        guard cpuProcessPollingTask == nil else { return }
        cpuProcessPollingTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshCPUProcesses(at: Date())
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                guard await MainActor.run(body: { self.needsCPUProcessPolling }) else { continue }
                await self.refreshCPUProcesses(at: Date())
            }
        }
    }

    private func startMemoryProcessPollingIfNeeded() {
        guard memoryProcessPollingTask == nil else { return }
        memoryProcessPollingTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshMemoryProcesses(at: Date())
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                guard await MainActor.run(body: { self.needsMemoryProcessPolling }) else { continue }
                await self.refreshMemoryProcesses(at: Date())
            }
        }
    }

    private func startFPSStatusPollingIfNeeded() {
        guard fpsStatusPollingTask == nil else { return }
        fpsStatusPollingTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshFPSStatus()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                guard await MainActor.run(body: { self.needsFPSStatusRefresh }) else { continue }
                await self.refreshFPSStatus()
            }
        }
    }

    private var surfaceActivitySummary: String {
        var surfaces: [String] = []
        if dashboardVisible {
            surfaces.append("dashboard:\(dashboardSection.rawValue)")
        }
        if cpuProcessPollingTask != nil {
            surfaces.append("cpu-processes")
        }
        if memoryProcessPollingTask != nil {
            surfaces.append("memory-processes")
        }
        if fpsStatusPollingTask != nil {
            surfaces.append("fps")
        }
        if privilegedTemperatureRefreshTask != nil {
            surfaces.append("priv-temp")
        }
        return surfaces.isEmpty ? "No active surfaces" : surfaces.joined(separator: " • ")
    }

    private var currentEnergyModeLabel: String {
        ProcessInfo.processInfo.isLowPowerModeEnabled ? "Low Power" : "Automatic"
    }

    private func refreshCPUCompactCharts(forceReload: Bool) async {
        let window = settingsController.compactCPUChartWindow
        let needsHydration = cpuUsageSurfaceStore.needsHydration(for: window) || cpuLoadSurfaceStore.needsHydration(for: window)
        guard forceReload || needsHydration else {
            return
        }

        async let user = series(for: .cpuUserPercent, window: window, maxPoints: 120)
        async let system = series(for: .cpuSystemPercent, window: window, maxPoints: 120)
        async let load1 = series(for: .cpuLoadAverage1, window: window, maxPoints: 120)
        async let load5 = series(for: .cpuLoadAverage5, window: window, maxPoints: 120)
        async let load15 = series(for: .cpuLoadAverage15, window: window, maxPoints: 120)

        cpuUsageSurfaceStore.setChartSamples(
            user: await user,
            system: await system,
            window: window
        )
        cpuLoadSurfaceStore.setChartSamples(load1: await load1, load5: await load5, load15: await load15, window: window)
        performanceDiagnosticsStore.recordCompactChartReload()
    }

    private func refreshBatteryCharts(forceReload: Bool) async {
        let window = settingsController.batteryChartWindow
        guard forceReload || batteryFeatureStore.chargeSamples.isEmpty else {
            return
        }

        async let charge = series(for: .batteryChargePercent, window: window, maxPoints: 120)
        async let power = series(for: .batteryPowerWatts, window: window, maxPoints: 120)
        batteryFeatureStore.setChartSamples(charge: await charge, power: await power, window: window)
        performanceDiagnosticsStore.recordCompactChartReload()
    }

    private func refreshNetworkCharts(forceReload: Bool) async {
        let window = settingsController.networkChartWindow
        guard forceReload || networkFeatureStore.inboundSamples.isEmpty else {
            return
        }

        async let inbound = series(for: .networkInBytesPerSec, window: window, maxPoints: 120)
        async let outbound = series(for: .networkOutBytesPerSec, window: window, maxPoints: 120)
        networkFeatureStore.setChartSamples(inbound: await inbound, outbound: await outbound, window: window)
        performanceDiagnosticsStore.recordCompactChartReload()
    }

    private func refreshDiskCharts(forceReload: Bool) async {
        let window = settingsController.diskChartWindow
        guard forceReload || diskFeatureStore.throughputSamples.isEmpty else {
            return
        }

        async let read = series(for: .diskReadBytesPerSec, window: window, maxPoints: 120)
        async let write = series(for: .diskWriteBytesPerSec, window: window, maxPoints: 120)
        async let throughput = series(for: .diskThroughputBytesPerSec, window: window, maxPoints: 120)
        diskFeatureStore.setChartSamples(read: await read, write: await write, throughput: await throughput, window: window)
        performanceDiagnosticsStore.recordCompactChartReload()
    }

    private func refreshNetworkContext(forceReload: Bool) async {
        guard forceReload || dashboardVisible else {
            return
        }

        let context = await networkContextResolver.snapshot(interfaceRates: telemetryStore.latestNetworkInterfaces())
        await MainActor.run {
            self.networkFeatureStore.updateContext(context)
        }
    }

    private func schedulePrivilegedTemperatureRefresh() {
        guard privilegedTemperatureRefreshTask == nil else { return }
        privilegedTemperatureRefreshTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                if self.settingsController.privilegedTemperatureEnabled,
                   (self.directTemperatureRuntimeState != nil || self.privilegedTemperaturePausedUntilRetry) {
                    _ = await self.attemptDirectTemperatureProbe()
                }

                await self.refreshPrivilegedTemperatureStatus()

                let interval = self.settingsController.globalSamplingInterval.clamped(to: 1...10)
                try? await Task.sleep(for: .seconds(interval))
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self.privilegedTemperatureRefreshTask = nil
                self.performanceDiagnosticsStore.updateSurfaceActivitySummary(self.surfaceActivitySummary)
            }
        }
        performanceDiagnosticsStore.updateSurfaceActivitySummary(surfaceActivitySummary)
    }

    func applyTemperatureSamples(
        from reading: PowermetricsTemperatureReading,
        at timestamp: Date
    ) async {
        let samples = [
            MetricSample(
                metricID: .temperaturePrimaryCelsius,
                timestamp: timestamp,
                value: reading.primaryCelsius,
                unit: .celsius
            ),
            MetricSample(
                metricID: .temperatureMaxCelsius,
                timestamp: timestamp,
                value: reading.maxCelsius,
                unit: .celsius
            )
        ]
        // Route direct IOHID samples through the same ingestion path as every
        // other provider. This keeps history, feature stores, visible surfaces,
        // and (critically) alert evaluation in one place and guarantees that a
        // direct probe is evaluated exactly once.
        await handle(batch: SamplingBatch(timestamp: timestamp, samples: samples, failures: []))
    }

    private func normalizedDirectTemperatureReading(
        from reading: PowermetricsTemperatureReading,
        fanSample: AppFanTelemetrySample,
        at timestamp: Date
    ) -> PowermetricsTemperatureReading {
        let temperatureChannels = reading.channels.map { channel in
            SensorReading(
                id: channel.id,
                rawName: channel.rawName,
                displayName: channel.displayName,
                category: channel.category,
                channelType: channel.channelType,
                value: channel.value,
                source: "direct-iohid",
                timestamp: timestamp
            )
        }

        let allChannels = deduplicatedChannels(channels: temperatureChannels + fanSample.channels)
        let sourceChain = deduplicatedSourceChain(["direct-iohid", "smc"])
        let sourceDiagnostics = [
            SensorSourceDiagnostic(
                source: "direct-iohid",
                healthy: true,
                message: "Read temperature channels directly from IOHID without launching the helper"
            ),
            fanSample.diagnostic
        ]
        let fanTelemetryAvailable = fanSample.hasFanHardware ? !fanSample.channels.isEmpty : true

        return PowermetricsTemperatureReading(
            primaryCelsius: reading.primaryCelsius,
            maxCelsius: reading.maxCelsius,
            sensorCount: reading.sensorCount,
            sensors: reading.sensors,
            channels: allChannels,
            source: "direct-iohid",
            sourceChain: sourceChain,
            sourceDiagnostics: sourceDiagnostics,
            fanTelemetryAvailable: fanTelemetryAvailable,
            fanCount: fanSample.fanCount
        )
    }

    private func publishTemperatureReading(
        _ reading: PowermetricsTemperatureReading,
        statusMessage: String,
        lastSuccessMessage: String?,
        healthy: Bool,
        capturedAt: Date,
        fanHealthy: Bool,
        channelsAvailable: [SensorChannelType],
        activeSourceChain: [String],
        sourceDiagnostics: [SensorSourceDiagnostic]
    ) async {
        let mappedChannels = reading.channels
            .map { SensorDisplayNameMapper.present($0) }
            .sorted { lhs, rhs in
                if lhs.category != rhs.category {
                    return lhs.category.rawValue < rhs.category.rawValue
                }
                if lhs.channelType != rhs.channelType {
                    return lhs.channelType.rawValue < rhs.channelType.rawValue
                }
                if lhs.value != rhs.value {
                    return lhs.value > rhs.value
                }
                return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
            }
        let deduplicatedChannels = mappedChannels.reduce(into: [SensorReading]()) { channels, channel in
            let alreadyIncluded = channels.contains {
                $0.category == channel.category
                    && $0.channelType == channel.channelType
                    && (
                        ($0.category == .battery && $0.channelType == .temperatureCelsius)
                        || $0.displayName.localizedCaseInsensitiveCompare(channel.displayName) == .orderedSame
                    )
            }
            guard !alreadyIncluded else { return }
            channels.append(channel)
        }

        if deduplicatedChannels.isEmpty && !healthy {
            telemetryStore.updateTemperatureTelemetryStatus(
                statusMessage: statusMessage,
                lastSuccessMessage: telemetryStore.privilegedTemperatureLastSuccessMessage,
                healthy: false
            )
            syncTemperatureFeatureStore()
            return
        }

        let fanChannelCount = deduplicatedChannels.filter { $0.channelType == .fanRPM }.count
        let reportedFanCount = reading.fanCount ?? 0
        let smcSourceSampled = activeSourceChain.contains("smc")
            || sourceDiagnostics.contains(where: { $0.source == "smc" })
        let smcDiagnostic = sourceDiagnostics.first { $0.source == "smc" }
        let fanParityGateBlocked: Bool
        let fanParityGateMessage: String?
        if reportedFanCount > 0 && fanChannelCount == 0 {
            fanParityGateBlocked = true
            fanParityGateMessage = "Fan hardware detected but no RPM telemetry is available from current enhanced probes."
        } else if reportedFanCount <= 0 {
            fanParityGateBlocked = false
            if smcSourceSampled, let message = smcDiagnostic?.message, !(message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                fanParityGateMessage = message
            } else {
                fanParityGateMessage = smcSourceSampled
                    ? "No fan hardware reported by AppleSMC."
                    : "Fan telemetry source has not been sampled yet."
            }
        } else {
            fanParityGateBlocked = false
            fanParityGateMessage = nil
        }

        let temperatureSensors = deduplicatedChannels
            .filter { $0.channelType == .temperatureCelsius }
            .map { TemperatureSensorReading(name: $0.displayName, celsius: $0.value) }

        let isNewObservation = telemetryStore.latestTemperatureCapturedAt.map { capturedAt > $0 } ?? true
        temperaturePaneModel.reconcileVisibleSensors(deduplicatedChannels)
        telemetryStore.updateTemperatureTelemetry(
            channels: deduplicatedChannels,
            temperatureSensors: temperatureSensors,
            statusMessage: statusMessage,
            lastSuccessMessage: lastSuccessMessage,
            healthy: healthy,
            fanHealthy: fanHealthy,
            channelsAvailable: channelsAvailable,
            activeSourceChain: activeSourceChain,
            sourceDiagnostics: sourceDiagnostics,
            fanParityGateBlocked: fanParityGateBlocked,
            fanParityGateMessage: fanParityGateMessage,
            capturedAt: capturedAt
        )
        if !deduplicatedChannels.isEmpty {
            settingsController.persistLatestTemperatureSnapshot(
                LatestTemperatureSnapshot(
                    channels: deduplicatedChannels,
                    temperatureSensors: temperatureSensors,
                    lastSuccessMessage: lastSuccessMessage,
                    sourceDiagnostics: sourceDiagnostics,
                    fanHealthy: fanHealthy,
                    channelsAvailable: channelsAvailable,
                    activeSourceChain: activeSourceChain,
                    fanParityGateBlocked: fanParityGateBlocked,
                    fanParityGateMessage: fanParityGateMessage,
                    capturedAt: capturedAt
                )
            )
        }
        syncTemperatureFeatureStore()
        // Status refreshes can reuse an old reading during retry backoff.
        // Recording it again after rollup would count that observation twice.
        guard isNewObservation else { return }
        await temperatureHistoryStore.append(
            channels: mappedChannels + aggregateTemperatureHistoryChannels()
        )
        await refreshHistoryStatus()
        telemetryStore.recordTemperatureHistoryAppend()
    }

    private func aggregateTemperatureHistoryChannels() -> [SensorReading] {
        temperatureAggregateRows().map { row in
            SensorReading(
                id: row.id,
                rawName: row.displayName,
                displayName: row.displayName,
                category: row.category,
                channelType: .temperatureCelsius,
                value: row.value,
                source: "aggregate",
                timestamp: row.timestamp
            )
        }
    }

    private func isGPUSample(_ sample: MetricSample) -> Bool {
        switch sample.metricID {
        case .gpuProcessorPercent, .gpuMemoryPercent:
            return true
        default:
            return false
        }
    }

    private func isMemorySample(_ sample: MetricSample) -> Bool {
        switch sample.metricID {
        case .memoryUsedBytes,
             .memoryFreeBytes,
             .memoryCompressedBytes,
             .memorySwapUsedBytes,
             .memorySwapTotalBytes,
             .memoryActiveBytes,
             .memoryWiredBytes,
             .memoryCacheBytes,
             .memoryAppBytes,
             .memoryPressureLevel,
             .memoryPageInsBytesPerSec,
             .memoryPageOutsBytesPerSec:
            return true
        default:
            return false
        }
    }

    private func isPrivilegedTemperatureMetric(_ sample: MetricSample) -> Bool {
        sample.metricID == .temperaturePrimaryCelsius || sample.metricID == .temperatureMaxCelsius
    }

    private func deduplicatedChannels(channels: [SensorReading]) -> [SensorReading] {
        var seen = Set<String>()
        var output: [SensorReading] = []
        output.reserveCapacity(channels.count)

        for channel in channels {
            guard seen.insert(channel.id).inserted else { continue }
            output.append(channel)
        }

        return output
    }

    private func deduplicatedSourceChain(_ sourceChain: [String]) -> [String] {
        var seen = Set<String>()
        var output: [String] = []
        output.reserveCapacity(sourceChain.count)

        for source in sourceChain {
            let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            output.append(trimmed)
        }

        return output
    }

    private func relaunchBundleApplication() {
        runRelaunchCommand(
            .bundle(
                processID: ProcessInfo.processInfo.processIdentifier,
                bundleURL: Bundle.main.bundleURL
            )
        )
    }

    private func relaunchExecutableProcess() {
        runRelaunchCommand(
            .executable(
                processID: ProcessInfo.processInfo.processIdentifier,
                executablePath: CommandLine.arguments[0],
                arguments: Array(CommandLine.arguments.dropFirst()),
                currentDirectoryURL: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            )
        )
    }

    private func runRelaunchCommand(_ command: AppLifecycleRelaunchCommand) {
        let process = Process()
        process.executableURL = command.executableURL
        process.arguments = command.arguments

        if let nullDevice = FileHandle(forWritingAtPath: "/dev/null") {
            process.standardOutput = nullDevice
            process.standardError = nullDevice
        }

        do {
            try process.run()
            NSApp.terminate(nil)
        } catch {
            appLifecycleTransitionInProgress = false
            launchAtLoginStatusMessage = "Unable to restart PulseBar. Reopen it manually."
        }
    }

    private func updateLaunchAtLogin(enabled: Bool) async {
        guard isAppBundleRuntime else {
            launchAtLoginStatusMessage = "Launch at login requires app-bundle runtime."
            return
        }

        if #available(macOS 13.0, *) {
            do {
                if enabled {
                    try SMAppService.mainApp.register()
                    launchAtLoginStatusMessage = "Launch at login enabled"
                } else {
                    try await SMAppService.mainApp.unregister()
                    launchAtLoginStatusMessage = "Launch at login disabled"
                }
            } catch {
                launchAtLoginStatusMessage = "Launch-at-login update failed: \(error.localizedDescription)"
            }
        } else {
            launchAtLoginStatusMessage = "Launch at login requires macOS 13+"
        }
    }

    private func hydrateLatestSamplesFromPersistentHistory() async {
        let persistedLatest = await metricHistoryStore.latestByMetric()
        guard !persistedLatest.isEmpty else { return }

        await store.append(Array(persistedLatest.values))
        telemetryStore.latestSamples.merge(persistedLatest) { _, persisted in persisted }
        telemetryStore.sampleRevision &+= 1
    }

    private func metricHistoryStartupMessage() async -> String? {
        if let error = await metricHistoryStore.startupError() {
            return "Metric history database unavailable: \(error)"
        }
        return nil
    }

    private func refreshHistoryStatus() async {
        telemetryStore.setHistoryStartupStatus(
            metric: await metricHistoryStartupMessage(),
            memory: await memoryHistoryStartupMessage(),
            temperature: await temperatureHistoryStartupMessage()
        )
    }

    private func memoryHistoryStartupMessage() async -> String? {
        if let error = await memoryHistoryStore.startupError() {
            return "Memory history database unavailable: \(error)"
        }
        return nil
    }

    private func temperatureHistoryStartupMessage() async -> String? {
        if let error = await temperatureHistoryStore.startupError() {
            return "Temperature history database unavailable: \(error)"
        }
        return nil
    }
}
