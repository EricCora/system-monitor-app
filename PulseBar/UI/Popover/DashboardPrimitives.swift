import AppKit
import PulseBarCore
import SwiftUI

extension Color {
    static func pulseBarAdaptive(
        light: (Double, Double, Double, Double),
        dark: (Double, Double, Double, Double)
    ) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let source = isDark ? dark : light
            return NSColor(
                calibratedRed: CGFloat(source.0),
                green: CGFloat(source.1),
                blue: CGFloat(source.2),
                alpha: CGFloat(source.3)
            )
        })
    }
}

enum DashboardPalette {
    static var canvasTop: Color { RailTheme.background }
    static var canvasBottom: Color { RailTheme.background }
    static var cardTop: Color { RailTheme.background }
    static var cardBottom: Color { RailTheme.background }
    static var chromeFill: Color { .pulseBarAdaptive(light: (0.925, 0.925, 0.91, 1), dark: (0.105, 0.115, 0.13, 1)) }
    static var chromeBorder: Color { RailTheme.line }
    static var divider: Color { RailTheme.line }
    static var primaryText: Color { RailTheme.text }
    static var secondaryText: Color { RailTheme.muted }
    static var tertiaryText: Color { RailTheme.muted }
    static var windowBackground: Color { RailTheme.background }
    static var sectionFill: Color { RailTheme.background }
    static var insetFill: Color { .pulseBarAdaptive(light: (0.925, 0.925, 0.91, 1), dark: (0.105, 0.115, 0.13, 1)) }
    static var hoverFill: Color { .pulseBarAdaptive(light: (0.89, 0.89, 0.875, 1), dark: (0.15, 0.16, 0.18, 1)) }
    static var selectionFill: Color { .pulseBarAdaptive(light: (0.89, 0.89, 0.875, 1), dark: (0.15, 0.16, 0.18, 1)) }
    static var chartGrid: Color { RailTheme.muted }
    static var chartRule: Color { RailTheme.muted }
    static var chartAxisText: Color { RailTheme.muted }
    static var chartAxisStrong: Color { RailTheme.text }
    static var chartPlotTop: Color { RailTheme.background }
    static var chartPlotBottom: Color { RailTheme.background }
    static var chartPlotBorder: Color { RailTheme.line }
    static var shellHighlight: Color { .clear }
    static var shadow: Color { .clear }
    static var shadowHeavy: Color { .clear }
    static let success = Color(red: 0.20, green: 0.66, blue: 0.42)
    static let warning = Color(red: 0.90, green: 0.62, blue: 0.17)
    static var danger: Color { RailTheme.critical }
    static var cpuAccent: Color { RailTheme.accent }
    static let memoryAccent = Color(red: 0.84, green: 0.33, blue: 0.66)
    static let batteryAccent = Color(red: 0.18, green: 0.65, blue: 0.42)
    static let networkAccent = Color(red: 0.00, green: 0.62, blue: 0.78)
    static let diskAccent = Color(red: 0.95, green: 0.56, blue: 0.18)
    static let temperatureAccent = Color(red: 0.86, green: 0.30, blue: 0.26)
}

private struct DashboardSurfaceModifier: ViewModifier {
    let padding: CGFloat
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(RailTheme.background)
            .overlay(Rectangle().strokeBorder(RailTheme.line, lineWidth: 1))
    }
}

private struct DashboardInsetModifier: ViewModifier {
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        content
            .background(DashboardPalette.insetFill)
            .overlay(Rectangle().strokeBorder(RailTheme.line, lineWidth: 1))
    }
}

extension View {
    func dashboardSurface(padding: CGFloat = 10, cornerRadius: CGFloat = 8) -> some View {
        modifier(DashboardSurfaceModifier(padding: padding, cornerRadius: cornerRadius))
    }

    func dashboardInset(cornerRadius: CGFloat = 8) -> some View {
        modifier(DashboardInsetModifier(cornerRadius: cornerRadius))
    }

    func dashboardCanvasBackground() -> some View {
        background(RailTheme.background)
    }
}

extension DashboardPalette {
    static func chartPlotBackground(cornerRadius: CGFloat = DashboardChartTheme.defaultPlotCornerRadius, showsMinorGrid: Bool? = nil) -> some View {
        let resolvedRadius = cornerRadius
        return RoundedRectangle(cornerRadius: resolvedRadius, style: .continuous)
            .fill(
                LinearGradient(
                    colors: [
                        chartPlotTop,
                        chartPlotBottom
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay {
                if showsMinorGrid == true {
                    DashboardMinorGridOverlay()
                        .clipShape(RoundedRectangle(cornerRadius: resolvedRadius, style: .continuous))
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: resolvedRadius, style: .continuous)
                    .strokeBorder(chartPlotBorder.opacity(0.9), lineWidth: 1)
            )
    }
}

enum DashboardMinorGridGeometry {
    static let defaultSubdivisionCount = 4

    static func guideFractions(subdivisionCount: Int = defaultSubdivisionCount) -> [CGFloat] {
        guard subdivisionCount > 0 else { return [] }
        return (1...subdivisionCount).map { CGFloat($0) / CGFloat(subdivisionCount + 1) }
    }

    static func guidePositions(length: CGFloat, subdivisionCount: Int = defaultSubdivisionCount) -> [CGFloat] {
        guard length.isFinite, length > 0 else { return [] }
        return guideFractions(subdivisionCount: subdivisionCount).map { length * $0 }
    }
}

private struct DashboardMinorGridOverlay: View {
    var body: some View {
        GeometryReader { geometry in
            Canvas { context, size in
                var path = Path()
                for x in DashboardMinorGridGeometry.guidePositions(length: size.width) {
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                }

                for y in DashboardMinorGridGeometry.guidePositions(length: size.height) {
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: size.width, y: y))
                }

                context.stroke(
                    path,
                    with: .color(DashboardPalette.chartGrid.opacity(0.64)),
                    style: StrokeStyle(lineWidth: 1, dash: [2, 4], dashPhase: 1)
                )
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .allowsHitTesting(false)
    }
}

struct DashboardSectionLabel: View {
    let title: String
    var tint: Color = DashboardPalette.secondaryText

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .tracking(0.6)
            .foregroundStyle(tint)
    }
}

struct ChartLegendItem: Identifiable {
    let id: String
    let label: String
    let color: Color
    let valueText: String?

    init(id: String, label: String, color: Color, valueText: String? = nil) {
        self.id = id
        self.label = label
        self.color = color
        self.valueText = valueText
    }
}

struct ChartLegendStrip: View {
    let items: [ChartLegendItem]
    var minimumItemWidth: CGFloat = 118
    var hiddenItemIDs: Set<String> = []
    var onToggle: ((ChartLegendItem) -> Void)?

    private var columns: [GridItem] {
        [
            GridItem(
                .adaptive(minimum: minimumItemWidth),
                spacing: 10,
                alignment: .leading
            )
        ]
    }

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 7) {
            ForEach(items) { item in
                Button {
                    onToggle?(item)
                } label: {
                    HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(hiddenItemIDs.contains(item.id) ? DashboardPalette.tertiaryText : item.color)
                        .frame(width: 9, height: 9)

                    Text(item.label)
                        .font(.caption)
                        .foregroundStyle(DashboardPalette.secondaryText)
                        .lineLimit(1)

                    if let valueText = item.valueText {
                        Text(valueText)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(DashboardPalette.primaryText)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(hiddenItemIDs.contains(item.id) ? 0.45 : 1)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(onToggle == nil)
            }
        }
    }
}

struct DetachedPaneHeaderCard: View {
    let sectionTitle: String
    let title: String
    let subtitle: String?
    let valueText: String
    let badgeText: String
    var accent: Color

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                DashboardSectionLabel(title: sectionTitle, tint: accent)
                Text(title)
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .lineLimit(1)

                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(DashboardPalette.secondaryText)
                }
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 6) {
                Text(valueText)
                    .font(.system(size: 28, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(DashboardPalette.primaryText)

                Text(badgeText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DashboardPalette.secondaryText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(DashboardPalette.insetFill)
                    )
            }
        }
        .padding(12)
        .dashboardInset(cornerRadius: 16)
    }
}

