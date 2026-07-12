import AppKit
import SwiftUI
import PulseBarCore

struct QuickSettingsView: View {
    @ObservedObject var coordinator: AppCoordinator
    @ObservedObject var statusStore: DashboardStatusStore
    @ObservedObject var diagnosticsStore: PerformanceDiagnosticsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            quickCard("Profile") {
                Picker("Active Profile", selection: $coordinator.selectedProfileID) {
                    ForEach(ProfileID.allCases, id: \.self) { profile in
                        Text(profile.label).tag(profile)
                    }
                }
                .pickerStyle(.menu)

                Text(profileExplanation)
                    .font(.caption)
                    .foregroundStyle(DashboardPalette.secondaryText)
            }

            quickCard("Sampling") {
                HStack {
                    Text("Refresh Frequency")
                    Slider(value: $coordinator.globalSamplingInterval, in: 1...10, step: 1)
                    Text("\(Int(coordinator.globalSamplingInterval))s")
                        .monospacedDigit()
                        .foregroundStyle(DashboardPalette.secondaryText)
                }

                Toggle("Start PulseBar at login", isOn: $coordinator.launchAtLoginEnabled)

                if let message = coordinator.launchAtLoginStatusMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(DashboardPalette.secondaryText)
                }
            }

            quickCard("Charts") {
                HStack {
                    Text("Area Opacity")
                    Slider(value: $coordinator.chartAreaOpacity, in: 0.05...0.95, step: 0.01)
                    Text(String(format: "%.2f", coordinator.chartAreaOpacity))
                        .monospacedDigit()
                        .foregroundStyle(DashboardPalette.secondaryText)
                }

                Text("Detached charts support horizontal time-range zoom and double-click reset.")
                    .font(.caption)
                    .foregroundStyle(DashboardPalette.secondaryText)

                Toggle("Show minor grid", isOn: $coordinator.chartMinorGridEnabled)

                HStack {
                    Text("LPF Alpha")
                    Slider(value: $coordinator.chartSmoothingAlpha, in: 0.05...1.0, step: 0.05)
                    Text(String(format: "%.2f", coordinator.chartSmoothingAlpha))
                        .monospacedDigit()
                        .foregroundStyle(DashboardPalette.secondaryText)
                }
            }

            quickCard("Dashboard") {
                Picker("Preset", selection: $coordinator.dashboardLayout) {
                    ForEach(DashboardLayoutMode.allCases, id: \.self) { layout in
                        Text(layout.label).tag(layout)
                    }
                }
                .pickerStyle(.menu)

                Picker("Density", selection: $coordinator.dashboardDensity) {
                    ForEach(DashboardDensityMode.allCases, id: \.self) { density in
                        Text(density.label).tag(density)
                    }
                }
                .pickerStyle(.segmented)

                Text("\(coordinator.visibleDashboardCards.count) overview cards visible.")
                    .font(.caption)
                    .foregroundStyle(DashboardPalette.secondaryText)

                Divider()
                    .overlay(DashboardPalette.divider)

                ForEach(Array(coordinator.dashboardCardOrder.enumerated()), id: \.element) { index, card in
                    HStack(spacing: 8) {
                        Toggle(
                            card.label,
                            isOn: Binding(
                                get: { coordinator.dashboardCardVisibility[card] ?? true },
                                set: { coordinator.setDashboardCard(card, isVisible: $0) }
                            )
                        )

                        Spacer()

                        Button {
                            coordinator.moveDashboardCard(from: index, direction: -1)
                        } label: {
                            Image(systemName: "arrow.up")
                                .frame(width: 20, height: 20)
                        }
                        .help("Move \(card.label) up")
                        .disabled(index == 0)

                        Button {
                            coordinator.moveDashboardCard(from: index, direction: 1)
                        } label: {
                            Image(systemName: "arrow.down")
                                .frame(width: 20, height: 20)
                        }
                        .help("Move \(card.label) down")
                        .disabled(index == coordinator.dashboardCardOrder.count - 1)
                    }
                    .font(.caption)
                }

                Button {
                    coordinator.resetDashboardLayoutEditor()
                } label: {
                    Label("Reset Dashboard Layout", systemImage: "arrow.counterclockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }

            quickCard("Diagnostics") {
                if let message = statusStore.snapshot.privilegedTemperatureStatusMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(DashboardPalette.secondaryText)
                } else {
                    Text("Temperature sampling is \(statusStore.snapshot.privilegedTemperatureHealthy ? "healthy" : "degraded").")
                        .font(.caption)
                        .foregroundStyle(DashboardPalette.secondaryText)
                }

                Text(providerFailureSummary)
                    .font(.caption)
                    .foregroundStyle(DashboardPalette.secondaryText)

                diagnosticsLine("Batch avg", value: millisecondsText(diagnosticsStore.snapshot.averageBatchHandlerMilliseconds))
                diagnosticsLine("Chart prep avg", value: millisecondsText(diagnosticsStore.snapshot.averageChartPreparationMilliseconds))
                diagnosticsLine("CPU polls/min", value: "\(diagnosticsStore.snapshot.cpuProcessPollsPerMinute)")
                diagnosticsLine("Mem polls/min", value: "\(diagnosticsStore.snapshot.memoryProcessPollsPerMinute)")
                diagnosticsLine("FPS refreshes/min", value: "\(diagnosticsStore.snapshot.fpsStatusRefreshesPerMinute)")
                diagnosticsLine("Active surfaces", value: diagnosticsStore.snapshot.surfaceActivitySummary)
            }

            Button {
                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            } label: {
                Label("Open Full Settings", systemImage: "gearshape")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)

            Button(role: .destructive) {
                coordinator.quitApplication()
            } label: {
                Label("Quit PulseBar", systemImage: "power")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
        .foregroundStyle(DashboardPalette.primaryText)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func quickCard<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            DashboardSectionLabel(title: title.uppercased(), tint: DashboardPalette.cpuAccent)

            content()
        }
        .dashboardSurface(padding: 16, cornerRadius: 20)
    }

    private var providerFailureSummary: String {
        let count = statusStore.snapshot.providerFailureCount
        if count == 0 {
            return "No provider failures recorded in this session."
        }
        return "\(count) provider failure\(count == 1 ? "" : "s") recorded this session."
    }

    private var profileExplanation: String {
        switch coordinator.selectedProfileID {
        case .quiet:
            return "Quiet reduces menu noise and background activity."
        case .balanced:
            return "Balanced keeps the common metrics visible without extra churn."
        case .performance:
            return "Performance favors fast updates and broader telemetry."
        case .custom:
            return "Custom reflects your manual settings choices."
        }
    }

    private func diagnosticsLine(_ title: String, value: String) -> some View {
        HStack {
            Text(title)
                .foregroundStyle(DashboardPalette.secondaryText)
            Spacer()
            Text(value)
                .monospacedDigit()
        }
        .font(.caption)
    }

    private func millisecondsText(_ value: Double) -> String {
        String(format: "%.2f ms", value)
    }
}
