import Foundation
import PulseBarCore

struct MenuBarChipModel: Equatable {
    let metric: MenuBarMetricID
    let style: MenuBarMetricStyle
    let color: MenuBarMetricColor
    let valueText: String
    let fullText: String
    let batteryTimeText: String
    let sparklineValues: [Double]
}

struct MenuBarSummarySnapshot: Equatable {
    var chips: [MenuBarChipModel] = []
    var displayMode: MenuBarDisplayMode = .balanced
}

/// Everything the menu bar item draws. It publishes only real changes, so an
/// unchanged reading costs no SwiftUI update or status item layout.
@MainActor
final class MenuBarSummaryStore: ObservableObject {
    @Published private(set) var snapshot = MenuBarSummarySnapshot()

    func update(_ next: MenuBarSummarySnapshot) {
        guard next != snapshot else { return }
        snapshot = next
    }
}

extension MenuBarMetricStyle {
    /// Whether drawing this style reads the metric's recent values.
    var usesSparkline: Bool {
        switch self {
        case .pieValue, .graph, .sparklineValue, .history, .historyValue, .batteryStatus:
            return true
        case .text, .value, .label, .icon, .iconText:
            return false
        }
    }
}
