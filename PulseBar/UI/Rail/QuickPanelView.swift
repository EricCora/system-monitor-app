import PulseBarCore
import SwiftUI

/// The small panel that opens from the menu bar. Clicking a row opens that metric
/// in the full window.
struct QuickPanelView: View {
    @ObservedObject var coordinator: AppCoordinator
    @ObservedObject var processesStore: CPUProcessesSurfaceStore
    let onOpen: (DashboardSection) -> Void

    static let size = NSSize(width: 360, height: 620)

    private var processNames: [String] {
        RailProcessNames.disambiguated(processesStore.snapshot.entries.map { ($0.displayName, $0.pid) })
    }

    var body: some View {
        VStack(spacing: 0) {
            Text("PULSEBAR")
                .font(RailTheme.font(11, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                .padding(.horizontal, 14)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(RailTheme.line).frame(height: 1)
                }

            ForEach(coordinator.railRows()) { row in
                Button {
                    onOpen(row.section)
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(row.name)
                                .font(RailTheme.font(10))
                                .foregroundStyle(RailTheme.muted)
                            Text(row.value)
                                .font(RailTheme.font(20, weight: .medium))
                                .tracking(-0.5)
                                .foregroundStyle(row.severity == .normal ? RailTheme.text : RailTheme.critical)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                        .frame(width: 120, alignment: .leading)

                        sparkline(for: row.section)
                            .frame(height: 38)
                    }
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(RailTheme.line).frame(height: 1)
                }
                .accessibilityLabel("\(row.name), \(row.value). Open details.")
            }

            VStack(alignment: .leading, spacing: 2) {
                RailSectionLabel(title: "TOP CPU")
                ForEach(Array(processesStore.snapshot.entries.prefix(3).enumerated()), id: \.element.id) { index, process in
                    RailProcessRow(
                        name: processNames[index],
                        value: UnitsFormatter.format(process.cpuPercent, unit: .percent)
                    )
                }
                if processesStore.snapshot.entries.isEmpty {
                    RailProcessRow(name: "Collecting processes", value: "")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 112, alignment: .topLeading)

            HStack {
                Button("Open full view") {
                    onOpen(.cpu)
                }
                .foregroundStyle(RailTheme.accent)
                Spacer()
                Button("Settings") {
                    onOpen(.settings)
                }
                .foregroundStyle(RailTheme.muted)
            }
            .buttonStyle(.plain)
            .font(RailTheme.font(11))
            .padding(.horizontal, 14)
            .frame(minHeight: 38)
            .overlay(alignment: .top) {
                Rectangle().fill(RailTheme.line).frame(height: 1)
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(RailTheme.background)
        .foregroundStyle(RailTheme.text)
        .overlay(Rectangle().strokeBorder(RailTheme.line, lineWidth: 1))
        .onDisappear {
            // The full window owns the section while it's open.
            if !coordinator.hasLiveFullWindow {
                coordinator.resetDashboardSectionForPresentation()
            }
        }
    }

    private func sparkline(for section: DashboardSection) -> some View {
        let values = metric(for: section).map { coordinator.menuBarSparklineValues(for: $0) } ?? []
        return DashboardMiniChart(
            model: PreparedTimeSeriesChartModel.fromSparklineValues(values, color: RailTheme.accent),
            lineColor: RailTheme.accent,
            fillColor: .clear,
            showsPlotBackground: false
        )
        .accessibilityHidden(true)
    }

    private func metric(for section: DashboardSection) -> MenuBarMetricID? {
        switch section {
        case .cpu:
            return .cpu
        case .memory:
            return .memory
        case .temperature:
            return .temperature
        case .network:
            return .network
        case .disk:
            return .disk
        case .battery:
            return .battery
        case .overview, .settings:
            return nil
        }
    }
}
