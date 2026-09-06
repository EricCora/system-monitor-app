import SwiftUI
import PulseBarCore

struct MenuBarSummaryView: View {
    @ObservedObject var coordinator: AppCoordinator

    var body: some View {
        HStack(spacing: itemSpacing) {
            if enabledMetrics.isEmpty {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("PulseBar; no menu bar metrics selected")
                    .help("PulseBar — no menu bar metrics selected")
            } else {
                ForEach(enabledMetrics, id: \.self) { metric in
                    MenuBarMetricChip(
                        metric: metric,
                        style: coordinator.menuBarMetricStyle(for: metric),
                        color: coordinator.menuBarMetricColor(for: metric),
                        displayMode: coordinator.menuBarDisplayMode,
                        valueText: MenuBarMetricSummaryFormatter.valueText(
                            for: metric,
                            latestSamples: coordinator.latestSamples,
                            thermalState: coordinator.latestThermalState(),
                            throughputUnit: coordinator.throughputUnit
                        ),
                        fullText: MenuBarMetricSummaryFormatter.text(
                            for: metric,
                            latestSamples: coordinator.latestSamples,
                            thermalState: coordinator.latestThermalState(),
                            throughputUnit: coordinator.throughputUnit
                        ),
                        batteryTimeText: MenuBarMetricSummaryFormatter.batteryTimeText(
                            latestSamples: coordinator.latestSamples
                        ),
                        sparklineValues: coordinator.menuBarSparklineValues(for: metric)
                    )
                }
            }
        }
        .font(font)
    }

    private var enabledMetrics: [MenuBarMetricID] {
        MenuBarMetricID.allCases.filter { metric in
            switch metric {
            case .cpu:
                return coordinator.showCPUInMenu
            case .memory:
                return coordinator.showMemoryInMenu
            case .battery:
                return coordinator.showBatteryInMenu
            case .network:
                return coordinator.showNetworkInMenu
            case .disk:
                return coordinator.showDiskInMenu
            case .temperature:
                return coordinator.showTemperatureInMenu
            }
        }
    }

    private var itemSpacing: CGFloat {
        switch coordinator.menuBarDisplayMode {
        case .compact:
            return 6
        case .balanced:
            return 8
        case .dense:
            return 4
        }
    }

    private var font: Font {
        switch coordinator.menuBarDisplayMode {
        case .compact:
            return .system(size: 11, weight: .medium, design: .rounded)
        case .balanced:
            return .system(size: 11.5, weight: .semibold, design: .rounded)
        case .dense:
            return .system(size: 10.5, weight: .medium, design: .rounded)
        }
    }
}

private struct MenuBarMetricChip: View {
    let metric: MenuBarMetricID
    let style: MenuBarMetricStyle
    let color: MenuBarMetricColor
    let displayMode: MenuBarDisplayMode
    let valueText: String
    let fullText: String
    let batteryTimeText: String
    let sparklineValues: [Double]

    var body: some View {
        Group {
            switch style {
            case .text:
                Text(fullText)
                    .lineLimit(1)
            case .value:
                Text(valueText)
                    .lineLimit(1)
            case .label:
                Text(metric.shortMenuLabel)
                    .lineLimit(1)
            case .icon:
                Image(systemName: metric.systemImage)
                    .font(iconFont)
            case .iconText:
                HStack(spacing: 4) {
                    Image(systemName: metric.systemImage)
                        .font(iconFont)
                    Text(valueText)
                        .lineLimit(1)
                }
            case .pieValue:
                HStack(spacing: 4) {
                    MenuBarPieGauge(value: gaugeValue, tint: tintColor)
                    Text(valueText)
                        .lineLimit(1)
                }
            case .graph:
                MenuBarBarGraph(values: sparklineValues, tint: tintColor)
                    .frame(width: 28, height: 12)
            case .sparklineValue:
                HStack(spacing: 5) {
                    MenuBarBarGraph(values: sparklineValues, tint: tintColor)
                        .frame(width: 28, height: 12)
                    Text(valueText)
                        .lineLimit(1)
                }
            case .history:
                MenuBarHistoryGraph(values: sparklineValues, tint: tintColor)
                    .frame(width: 30, height: 13)
            case .historyValue:
                HStack(spacing: 5) {
                    MenuBarHistoryGraph(values: sparklineValues, tint: tintColor)
                        .frame(width: 30, height: 13)
                    Text(valueText)
                        .lineLimit(1)
                }
            case .batteryStatus:
                BatteryMenuBarStatus(
                    chargeFraction: gaugeValue,
                    timeText: batteryTimeText,
                    percentText: valueText,
                    tint: tintColor
                )
            }
        }
        .foregroundStyle(tintColor)
    }

    private var iconFont: Font {
        switch displayMode {
        case .compact:
            return .system(size: 10, weight: .semibold)
        case .balanced:
            return .system(size: 10.5, weight: .semibold)
        case .dense:
            return .system(size: 9.5, weight: .semibold)
        }
    }

    private var tintColor: Color {
        color.swiftUIColor
    }

    private var gaugeValue: Double {
        guard let value = sparklineValues.last else { return 0 }
        switch metric {
        case .cpu, .battery:
            return min(max(value / 100, 0), 1)
        case .temperature:
            return min(max(value / 100, 0), 1)
        case .memory, .network, .disk:
            let maxValue = max(sparklineValues.max() ?? 1, 1)
            return min(max(value / maxValue, 0), 1)
        }
    }
}

private extension MenuBarMetricColor {
    var swiftUIColor: Color {
        switch self {
        case .blue:
            return .blue
        case .purple:
            return .purple
        case .pink:
            return .pink
        case .green:
            return .green
        case .cyan:
            return .cyan
        case .orange:
            return .orange
        case .yellow:
            return .yellow
        case .red:
            return .red
        case .white:
            return .white
        }
    }
}

private struct BatteryMenuBarStatus: View {
    let chargeFraction: Double
    let timeText: String
    let percentText: String
    let tint: Color

    var body: some View {
        HStack(spacing: 4) {
            BatteryMenuBarIcon(chargeFraction: chargeFraction, tint: tint)

            VStack(alignment: .leading, spacing: -1) {
                Text(timeText)
                Text(percentText)
            }
            .font(.system(size: 9, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Battery \(percentText), \(timeText) remaining")
    }
}

private struct BatteryMenuBarIcon: View {
    let chargeFraction: Double
    let tint: Color

    var body: some View {
        ZStack(alignment: .bottom) {
            RoundedRectangle(cornerRadius: 2.5)
                .stroke(.primary.opacity(0.9), lineWidth: 1.3)

            RoundedRectangle(cornerRadius: 1.5)
                .fill(tint)
                .frame(height: max(2, 15 * min(max(chargeFraction, 0), 1)))
                .padding(2)
        }
        .frame(width: 11, height: 19)
    }
}

private struct MenuBarPieGauge: View {
    let value: Double
    let tint: Color

    var body: some View {
        ZStack {
            Circle()
                .stroke(tint.opacity(0.22), lineWidth: 2)
            Circle()
                .trim(from: 0, to: min(max(value, 0), 1))
                .stroke(tint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 13, height: 13)
    }
}

private struct MenuBarBarGraph: View {
    let values: [Double]
    let tint: Color

    var body: some View {
        DashboardMiniChart(
            model: PreparedTimeSeriesChartModel.fromMenuBarBars(values, color: tint),
            lineColor: tint,
            showsPlotBackground: false,
            plotCornerRadius: 2
        )
    }
}

private struct MenuBarHistoryGraph: View {
    let values: [Double]
    let tint: Color

    var body: some View {
        DashboardMiniChart(
            model: PreparedTimeSeriesChartModel.fromMenuBarHistory(values, color: tint),
            lineColor: tint,
            showsPlotBackground: false,
            plotCornerRadius: 2
        )
    }
}

private extension MenuBarMetricID {
    var shortMenuLabel: String {
        switch self {
        case .cpu:
            return "CPU"
        case .memory:
            return "MEM"
        case .battery:
            return "BAT"
        case .network:
            return "NET"
        case .disk:
            return "DSK"
        case .temperature:
            return "TEMP"
        }
    }
}
