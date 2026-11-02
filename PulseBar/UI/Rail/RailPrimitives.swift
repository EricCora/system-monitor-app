import AppKit
import PulseBarCore
import SwiftUI

/// Colours for the rail UI. Each follows the system appearance. The accent marks
/// selection and data; `critical` is reserved for things that need attention.
enum RailTheme {
    static let background = Color.pulseBarAdaptive(light: (0.965, 0.965, 0.953, 1), dark: (0.059, 0.067, 0.075, 1))
    static let line = Color.pulseBarAdaptive(light: (0.82, 0.82, 0.80, 1), dark: (0.165, 0.176, 0.192, 1))
    static let text = Color.pulseBarAdaptive(light: (0.086, 0.094, 0.102, 1), dark: (0.914, 0.918, 0.925, 1))
    static let muted = Color.pulseBarAdaptive(light: (0.33, 0.34, 0.36, 1), dark: (0.608, 0.624, 0.651, 1))
    static let accent = Color.pulseBarAdaptive(light: (0.56, 0.28, 0.0, 1), dark: (1.0, 0.706, 0.298, 1))
    static let onAccent = Color.pulseBarAdaptive(light: (1, 1, 1, 1), dark: (0.059, 0.067, 0.075, 1))
    static let critical = Color.pulseBarAdaptive(light: (0.71, 0.14, 0.09, 1), dark: (1.0, 0.45, 0.42, 1))
    static let secondarySeries = Color.pulseBarAdaptive(light: (0.36, 0.37, 0.39, 1), dark: (0.725, 0.737, 0.761, 1))

    static func font(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

struct RailSectionLabel: View {
    let title: String

    var body: some View {
        Text(title)
            .font(RailTheme.font(11, weight: .medium))
            .foregroundStyle(RailTheme.muted)
    }
}

/// Tick-mark meter. Canvas keeps dozens of ticks cheap to redraw every sample.
struct RailMeter: View {
    /// 0...1
    let fraction: Double
    var tint: Color = RailTheme.accent

    var body: some View {
        Canvas { context, size in
            let tickWidth: CGFloat = 2
            let pitch: CGFloat = 4
            let count = max(1, Int(size.width / pitch))
            let lit = Int((min(max(fraction, 0), 1) * Double(count)).rounded())
            for index in 0..<count {
                let rect = CGRect(x: CGFloat(index) * pitch, y: 0, width: tickWidth, height: size.height)
                context.fill(Path(rect), with: .color(index < lit ? tint : RailTheme.line))
            }
        }
        .frame(height: 11)
        .accessibilityElement()
        .accessibilityValue(RailFormat.percent(fraction * 100))
    }
}

struct RailMeterRow: View {
    let title: String
    let fraction: Double
    let value: String
    var titleWidth: CGFloat = 100
    var tint: Color = RailTheme.accent

    var body: some View {
        HStack(spacing: 10) {
            Text(title)
                .foregroundStyle(RailTheme.muted)
                .frame(width: titleWidth, alignment: .leading)
            RailMeter(fraction: fraction, tint: tint)
            Text(value)
                .foregroundStyle(RailTheme.text)
                .frame(width: 76, alignment: .trailing)
        }
        .font(RailTheme.font(12))
        .accessibilityElement(children: .combine)
    }
}

struct RailKeyValueRow: View {
    let title: String
    let value: String
    var valueColor: Color = RailTheme.text

    var body: some View {
        HStack {
            Text(title)
                .foregroundStyle(RailTheme.muted)
            Spacer(minLength: 12)
            Text(value)
                .foregroundStyle(valueColor)
                .lineLimit(1)
        }
        .font(RailTheme.font(13))
        .frame(minHeight: 30)
        .overlay(alignment: .bottom) {
            Rectangle().fill(RailTheme.line).frame(height: 1)
        }
        .accessibilityElement(children: .combine)
    }
}

struct RailProcessRow: View {
    let name: String
    let value: String

    var body: some View {
        HStack {
            Text(name)
                .foregroundStyle(RailTheme.text)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 12)
            Text(value)
                .foregroundStyle(RailTheme.muted)
        }
        .font(RailTheme.font(13))
        .frame(minHeight: 27)
        .accessibilityElement(children: .combine)
    }
}

enum RailProcessNames {
    /// Adds the process ID only where several processes share a name.
    static func disambiguated(_ names: [(name: String, pid: Int32)]) -> [String] {
        var counts: [String: Int] = [:]
        for entry in names {
            counts[entry.name, default: 0] += 1
        }
        return names.map { entry in
            (counts[entry.name] ?? 0) > 1 && entry.pid > 0 ? "\(entry.name) (\(entry.pid))" : entry.name
        }
    }
}

struct RailTimeRangePicker: View {
    let options: [ChartWindow]
    @Binding var selection: ChartWindow

    var body: some View {
        HStack(spacing: 12) {
            ForEach(options, id: \.self) { window in
                Button(window.label) {
                    selection = window
                }
                .buttonStyle(.plain)
                .font(RailTheme.font(12, weight: selection == window ? .semibold : .regular))
                .foregroundStyle(selection == window ? RailTheme.accent : RailTheme.muted)
                .accessibilityLabel(window.accessibilityLabel)
                .accessibilityAddTraits(selection == window ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Time range")
    }
}

/// The one big chart at the top of every metric screen.
struct RailChart: View {
    let model: PreparedTimeSeriesChartModel
    var legend: [RailChartLegendItem] = []
    var trailingNote: String?
    var accessibilityText: String
    var onExpand: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                gridLines
                if model.isEmpty {
                    Text("Collecting samples")
                        .font(RailTheme.font(12))
                        .foregroundStyle(RailTheme.muted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    DashboardMiniChart(model: model, showsPlotBackground: false)
                }
                if let onExpand {
                    Button(action: onExpand) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(RailTheme.muted)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Open zoomable chart")
                    .accessibilityLabel("Open zoomable chart")
                }
            }
            .frame(height: 176)
            .overlay(Rectangle().strokeBorder(RailTheme.line, lineWidth: 1))
            .accessibilityElement(children: .contain)
            .accessibilityLabel(accessibilityText)

            if !legend.isEmpty || trailingNote != nil {
                HStack(spacing: 16) {
                    ForEach(legend) { item in
                        HStack(spacing: 5) {
                            Rectangle().fill(item.color).frame(width: 10, height: 2)
                            Text(item.title)
                        }
                    }
                    Spacer(minLength: 0)
                    if let trailingNote {
                        Text(trailingNote)
                    }
                }
                .font(RailTheme.font(11))
                .foregroundStyle(RailTheme.muted)
            }
        }
    }

    private var gridLines: some View {
        GeometryReader { proxy in
            Path { path in
                for fraction in [0.25, 0.5, 0.75] {
                    let y = proxy.size.height * fraction
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: proxy.size.width, y: y))
                }
            }
            .stroke(RailTheme.line, lineWidth: 1)
        }
        .accessibilityHidden(true)
    }
}

struct RailChartLegendItem: Identifiable {
    let title: String
    let color: Color

    var id: String { title }
}

/// Chart whose data comes from history queries. Reloads on `refreshID`, so callers
/// choose how often to touch the database.
struct RailHistoryChart<RefreshID: Hashable>: View {
    let refreshID: RefreshID
    var legend: [RailChartLegendItem] = []
    var accessibilityText: String
    var onExpand: (() -> Void)?
    let modelProvider: () async -> PreparedTimeSeriesChartModel

    @State private var model = PreparedTimeSeriesChartModel.empty

    var body: some View {
        RailChart(model: model, legend: legend, accessibilityText: accessibilityText, onExpand: onExpand)
            .task(id: refreshID) {
                model = await modelProvider()
            }
    }
}

/// Live two-series chart built from samples a feature store keeps current.
enum RailChartModels {
    static func lines(
        _ series: [(key: String, label: String, color: Color, samples: [MetricSample])],
        window: ChartWindow,
        smoothingAlpha: Double
    ) -> PreparedTimeSeriesChartModel {
        PreparedTimeSeriesChartModel.fromMetricHistory(
            series: series.map { entry in
                ChartMetricSeriesDescriptor(
                    key: entry.key,
                    label: entry.label,
                    color: entry.color,
                    samples: entry.samples.map {
                        MetricHistoryPoint(timestamp: $0.timestamp, value: $0.value, unit: $0.unit)
                    }
                )
            },
            baseline: .zero(minimumSpan: 1, paddingFraction: 0.08),
            renderStyle: .lineOnly,
            window: window,
            smoothingAlpha: smoothingAlpha,
            sampleBudget: .compactChart
        )
    }
}
