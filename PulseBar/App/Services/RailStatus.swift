import Foundation
import PulseBarCore

enum RailSeverity: Equatable {
    case normal
    case warning
    case critical
}

struct RailMetricRow: Identifiable, Equatable {
    let section: DashboardSection
    let name: String
    let key: Character
    let value: String
    let note: String?
    let severity: RailSeverity

    var id: DashboardSection { section }
}

/// When a metric needs attention. Colour on the rail means only this.
enum RailStatusPolicy {
    static let memoryWarningPercent = 75.0
    static let memoryCriticalPercent = 90.0
    static let diskWarningBytes = 10.0 * 1_073_741_824
    static let diskCriticalBytes = 3.0 * 1_073_741_824
    static let batteryWarningPercent = 20.0
    static let batteryCriticalPercent = 10.0

    static func memory(pressurePercent: Double) -> RailSeverity {
        if pressurePercent >= memoryCriticalPercent { return .critical }
        if pressurePercent >= memoryWarningPercent { return .warning }
        return .normal
    }

    static func temperature(thermalState: ThermalStateLevel) -> RailSeverity {
        switch thermalState {
        case .nominal, .fair:
            return .normal
        case .serious:
            return .warning
        case .critical:
            return .critical
        }
    }

    /// `smartStatusCode` follows `DiskProvider`: -1 means the drive reports it is failing.
    static func disk(freeBytes: Double?, smartStatusCode: Double?) -> RailSeverity {
        if smartStatusCode == -1 { return .critical }
        guard let freeBytes else { return .normal }
        if freeBytes < diskCriticalBytes { return .critical }
        if freeBytes < diskWarningBytes { return .warning }
        return .normal
    }

    static func battery(chargePercent: Double?, isCharging: Bool) -> RailSeverity {
        guard let chargePercent, !isCharging else { return .normal }
        if chargePercent <= batteryCriticalPercent { return .critical }
        if chargePercent <= batteryWarningPercent { return .warning }
        return .normal
    }
}

enum RailRowsBuilder {
    /// One row per metric, in rail order, from the latest samples.
    static func rows(
        latestSamples: [MetricID: MetricSample],
        thermalState: ThermalStateLevel,
        throughputUnit: ThroughputDisplayUnit
    ) -> [RailMetricRow] {
        let pressure = latestSamples[.memoryPressureLevel]?.value
        let freeBytes = latestSamples[.diskFreeBytes]?.value
        let charge = latestSamples[.batteryChargePercent]?.value
        let isCharging = (latestSamples[.batteryIsCharging]?.value ?? 0) >= 0.5
        let networkTotal = (latestSamples[.networkInBytesPerSec]?.value ?? 0)
            + (latestSamples[.networkOutBytesPerSec]?.value ?? 0)

        let memorySeverity = RailStatusPolicy.memory(pressurePercent: pressure ?? 0)
        let temperatureSeverity = RailStatusPolicy.temperature(thermalState: thermalState)
        let diskSeverity = RailStatusPolicy.disk(
            freeBytes: freeBytes,
            smartStatusCode: latestSamples[.diskSMARTStatusCode]?.value
        )
        let batterySeverity = RailStatusPolicy.battery(chargePercent: charge, isCharging: isCharging)

        return [
            RailMetricRow(
                section: .cpu,
                name: "CPU",
                key: "c",
                value: latestSamples[.cpuTotalPercent].map { RailFormat.percent($0.value) } ?? "--",
                note: nil,
                severity: .normal
            ),
            RailMetricRow(
                section: .memory,
                name: "MEMORY",
                key: "m",
                value: pressure.map(RailFormat.percent) ?? "--",
                note: memorySeverity == .normal ? nil : "high pressure",
                severity: memorySeverity
            ),
            RailMetricRow(
                section: .temperature,
                name: "TEMPERATURE",
                key: "t",
                value: latestSamples[.temperaturePrimaryCelsius].map { RailFormat.wholeCelsius($0.value) }
                    ?? thermalState.shortLabel,
                note: temperatureSeverity == .normal ? nil : thermalState.label.lowercased(),
                severity: temperatureSeverity
            ),
            RailMetricRow(
                section: .network,
                name: "NETWORK",
                key: "n",
                value: RailFormat.rate(networkTotal, unit: throughputUnit),
                note: nil,
                severity: .normal
            ),
            RailMetricRow(
                section: .disk,
                name: "DISK FREE",
                key: "d",
                value: freeBytes.map { UnitsFormatter.format($0, unit: .bytes) } ?? "--",
                note: diskSeverity == .normal ? nil : "low space or drive issue",
                severity: diskSeverity
            ),
            RailMetricRow(
                section: .battery,
                name: "BATTERY",
                key: "b",
                value: charge.map(RailFormat.percent) ?? "--",
                note: batterySeverity == .normal ? nil : "low charge",
                severity: batterySeverity
            )
        ]
    }
}

enum RailFormat {
    /// Shared formatting, with "0" where the system formatter spells out "Zero".
    static func rate(_ value: Double, unit: ThroughputDisplayUnit) -> String {
        numericZero(UnitsFormatter.format(value, unit: .bytesPerSecond, throughputUnit: unit))
    }

    /// Battery current and power report direction by sign, and tiny negatives on AC.
    static func magnitude(_ value: Double, unit: MetricUnit, zeroBelow: Double) -> String {
        UnitsFormatter.format(abs(value) < zeroBelow ? 0 : abs(value), unit: unit)
    }

    private static func numericZero(_ text: String) -> String {
        text.hasPrefix("Zero ") ? "0 " + text.dropFirst(5) : text
    }

    static func percent(_ value: Double) -> String {
        String(format: "%.0f%%", value)
    }

    static func wholeCelsius(_ value: Double) -> String {
        String(format: "%.0f °C", value)
    }

    static func celsius(_ value: Double) -> String {
        String(format: "%.1f °C", value)
    }
}
