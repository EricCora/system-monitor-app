import PulseBarCore
import SwiftUI

/// The full PulseBar window: a rail of metrics and one focused screen.
struct RailWindowView: View {
    @ObservedObject var coordinator: AppCoordinator
    @ObservedObject var diagnosticsStore: PerformanceDiagnosticsStore

    var body: some View {
        Group {
            if coordinator.isFullWindowOnScreen {
                RailContentView(coordinator: coordinator, diagnosticsStore: diagnosticsStore)
            } else {
                // Off screen, nothing may observe telemetry.
                RailTheme.background
            }
        }
        .frame(minWidth: 860, minHeight: 600)
    }
}

private struct RailContentView: View {
    @ObservedObject var coordinator: AppCoordinator
    let diagnosticsStore: PerformanceDiagnosticsStore
    @StateObject private var paneController = DetachedMetricsPaneController()

    private var section: DashboardSection {
        coordinator.dashboardSection == .overview ? .cpu : coordinator.dashboardSection
    }

    var body: some View {
        HStack(spacing: 0) {
            rail
            Rectangle().fill(RailTheme.line).frame(width: 1)
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .background(RailTheme.background)
        .foregroundStyle(RailTheme.text)
        .environment(
            \.dashboardChartDisplayOptions,
            ChartDisplayOptions(
                showsMinorGrid: coordinator.chartMinorGridEnabled,
                smoothingAlpha: coordinator.chartSmoothingAlpha,
                areaOpacity: coordinator.chartAreaOpacity
            )
        )
        .task {
            coordinator.refreshDashboardSurface()
        }
        .onDisappear {
            paneController.shutdown()
        }
    }

    private var rail: some View {
        VStack(spacing: 0) {
            Text("PULSEBAR")
                .font(RailTheme.font(12, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .padding(.horizontal, 14)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(RailTheme.line).frame(height: 1)
                }

            ForEach(coordinator.railRows()) { row in
                RailRowButton(row: row, isSelected: section == row.section) {
                    coordinator.setDashboardSection(row.section)
                }
            }

            RailSettingsButton(isSelected: section == .settings) {
                coordinator.setDashboardSection(.settings)
            }
        }
        .frame(width: 230)
    }

    @ViewBuilder
    private var detail: some View {
        switch section {
        case .overview, .cpu:
            RailCPUScreen(
                coordinator: coordinator,
                paneController: paneController,
                usageStore: coordinator.cpuUsageSurfaceStore,
                loadStore: coordinator.cpuLoadSurfaceStore,
                processesStore: coordinator.cpuProcessesSurfaceStore,
                gpuStore: coordinator.cpuGPUSurfaceStore,
                fpsStore: coordinator.cpuFPSSurfaceStore
            )
        case .memory:
            RailMemoryScreen(
                coordinator: coordinator,
                paneController: paneController,
                store: coordinator.memoryFeatureStore
            )
        case .temperature:
            RailTemperatureScreen(
                coordinator: coordinator,
                paneController: paneController,
                store: coordinator.temperatureFeatureStore
            )
        case .network:
            RailNetworkScreen(coordinator: coordinator, store: coordinator.networkFeatureStore)
        case .disk:
            RailDiskScreen(coordinator: coordinator, store: coordinator.diskFeatureStore)
        case .battery:
            RailBatteryScreen(coordinator: coordinator, store: coordinator.batteryFeatureStore)
        case .settings:
            SettingsView(coordinator: coordinator, diagnosticsStore: diagnosticsStore)
        }
    }
}

private struct RailRowButton: View {
    let row: RailMetricRow
    let isSelected: Bool
    let action: () -> Void

    private var valueColor: Color {
        if isSelected { return RailTheme.onAccent }
        return row.severity == .normal ? RailTheme.text : RailTheme.critical
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(row.name)
                    Spacer()
                    Text(String(row.key))
                }
                .font(RailTheme.font(11))
                .foregroundStyle(isSelected ? RailTheme.onAccent : RailTheme.muted)

                Text(row.value)
                    .font(RailTheme.font(22, weight: .medium))
                    .tracking(-0.6)
                    .foregroundStyle(valueColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)

                if let note = row.note {
                    Text(note)
                        .font(RailTheme.font(11))
                        .foregroundStyle(isSelected ? RailTheme.onAccent : RailTheme.critical)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(isSelected ? RailTheme.accent : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(KeyEquivalent(row.key), modifiers: [])
        .overlay(alignment: .bottom) {
            Rectangle().fill(RailTheme.line).frame(height: 1)
        }
        .accessibilityLabel("\(row.name), \(row.value)\(row.note.map { ", \($0)" } ?? "")")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct RailSettingsButton: View {
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Text("SETTINGS")
                Spacer()
                Text(",")
            }
            .font(RailTheme.font(11))
            .foregroundStyle(isSelected ? RailTheme.onAccent : RailTheme.muted)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(isSelected ? RailTheme.accent : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(",", modifiers: [])
        .accessibilityLabel("Settings")
    }
}
