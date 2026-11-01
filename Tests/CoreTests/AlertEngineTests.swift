import Foundation
import XCTest
@testable import PulseBarCore

final class AlertEngineTests: XCTestCase {
    actor Recorder {
        var count: Int = 0

        func hit() {
            count += 1
        }

        func value() -> Int {
            count
        }
    }

    func testAlertTriggersAfterDurationThreshold() async {
        let recorder = Recorder()
        let engine = AlertEngine(
            rule: AlertRule(metricID: .cpuTotalPercent, threshold: 80, durationSeconds: 10, isEnabled: true),
            cooldownSeconds: 1
        ) { _, _ in
            await recorder.hit()
        }

        let start = Date()

        await engine.process(samples: [
            MetricSample(metricID: .cpuTotalPercent, timestamp: start, value: 81, unit: .percent)
        ])

        await engine.process(samples: [
            MetricSample(metricID: .cpuTotalPercent, timestamp: start.addingTimeInterval(11), value: 82, unit: .percent)
        ])

        let count = await recorder.value()
        XCTAssertEqual(count, 1)
    }

    func testThresholdContinuityResetsAfterLongObservationGap() async {
        let recorder = Recorder()
        let engine = AlertEngine(
            rule: AlertRule(metricID: .cpuTotalPercent, threshold: 80, durationSeconds: 20, isEnabled: true),
            cooldownSeconds: 1
        ) { _, _ in
            await recorder.hit()
        }

        let start = Date()
        for offset in [0, 10, 41, 51, 61] {
            await engine.process(samples: [
                MetricSample(
                    metricID: .cpuTotalPercent,
                    timestamp: start.addingTimeInterval(TimeInterval(offset)),
                    value: 85,
                    unit: .percent
                )
            ])
            if offset == 41 {
                let count = await recorder.value()
                XCTAssertEqual(count, 0, "A gap over 30 seconds must start a new threshold interval.")
            }
        }

        let count = await recorder.value()
        XCTAssertEqual(count, 1)
    }

    func testDuplicateAndOlderSamplesDoNotResetThresholdContinuity() async {
        let recorder = Recorder()
        let engine = AlertEngine(
            rule: AlertRule(metricID: .cpuTotalPercent, threshold: 80, durationSeconds: 10, isEnabled: true)
        ) { _, _ in await recorder.hit() }
        let start = Date()
        for offset in [0, 5, 5, 2, 10] {
            await engine.process(samples: [
                MetricSample(metricID: .cpuTotalPercent, timestamp: start.addingTimeInterval(Double(offset)), value: 85, unit: .percent)
            ])
        }
        let count = await recorder.value()
        XCTAssertEqual(count, 1)
    }

    func testUnrelatedMetricBatchDoesNotBreakRuleContinuity() async {
        let recorder = Recorder()
        let engine = AlertEngine(
            rules: [
                AlertRule(metricID: .cpuTotalPercent, threshold: 80, durationSeconds: 10, isEnabled: true),
                AlertRule(metricID: .temperatureMaxCelsius, threshold: 90, durationSeconds: 10, isEnabled: true)
            ],
            cooldownSeconds: 1
        ) { _, _ in
            await recorder.hit()
        }

        let start = Date()
        await engine.process(samples: [
            MetricSample(metricID: .cpuTotalPercent, timestamp: start, value: 85, unit: .percent)
        ])
        await engine.process(samples: [
            MetricSample(
                metricID: .temperatureMaxCelsius,
                timestamp: start.addingTimeInterval(10),
                value: 95,
                unit: .celsius
            )
        ])
        await engine.process(samples: [
            MetricSample(
                metricID: .cpuTotalPercent,
                timestamp: start.addingTimeInterval(11),
                value: 85,
                unit: .percent
            )
        ])

        let count = await recorder.value()
        XCTAssertEqual(count, 1)
    }

    func testAlertResetsWhenValueDropsBelowThreshold() async {
        let recorder = Recorder()
        let engine = AlertEngine(
            rule: AlertRule(metricID: .cpuTotalPercent, threshold: 80, durationSeconds: 10, isEnabled: true),
            cooldownSeconds: 1
        ) { _, _ in
            await recorder.hit()
        }

        let start = Date()

        await engine.process(samples: [
            MetricSample(metricID: .cpuTotalPercent, timestamp: start, value: 90, unit: .percent)
        ])

        await engine.process(samples: [
            MetricSample(metricID: .cpuTotalPercent, timestamp: start.addingTimeInterval(5), value: 50, unit: .percent)
        ])

        await engine.process(samples: [
            MetricSample(metricID: .cpuTotalPercent, timestamp: start.addingTimeInterval(11), value: 90, unit: .percent)
        ])

        let count = await recorder.value()
        XCTAssertEqual(count, 0)
    }

    func testMultipleRulesCanTriggerIndependently() async {
        let recorder = Recorder()
        let engine = AlertEngine(
            rules: [
                AlertRule(metricID: .cpuTotalPercent, threshold: 80, durationSeconds: 5, isEnabled: true),
                AlertRule(metricID: .temperatureMaxCelsius, threshold: 90, durationSeconds: 5, isEnabled: true)
            ],
            cooldownSeconds: 1
        ) { _, _ in
            await recorder.hit()
        }

        let start = Date()
        await engine.process(samples: [
            MetricSample(metricID: .cpuTotalPercent, timestamp: start, value: 85, unit: .percent),
            MetricSample(metricID: .temperatureMaxCelsius, timestamp: start, value: 95, unit: .celsius)
        ])

        await engine.process(samples: [
            MetricSample(metricID: .cpuTotalPercent, timestamp: start.addingTimeInterval(6), value: 85, unit: .percent),
            MetricSample(metricID: .temperatureMaxCelsius, timestamp: start.addingTimeInterval(6), value: 95, unit: .celsius)
        ])

        let count = await recorder.value()
        XCTAssertEqual(count, 2)
    }

    func testBelowOrEqualComparisonTriggers() async {
        let recorder = Recorder()
        let engine = AlertEngine(
            rule: AlertRule(
                metricID: .diskFreeBytes,
                threshold: 20,
                durationSeconds: 5,
                isEnabled: true,
                comparison: .belowOrEqual
            ),
            cooldownSeconds: 1
        ) { _, _ in
            await recorder.hit()
        }

        let start = Date()

        await engine.process(samples: [
            MetricSample(metricID: .diskFreeBytes, timestamp: start, value: 19, unit: .bytes)
        ])
        await engine.process(samples: [
            MetricSample(metricID: .diskFreeBytes, timestamp: start.addingTimeInterval(6), value: 18, unit: .bytes)
        ])

        let count = await recorder.value()
        XCTAssertEqual(count, 1)
    }

    func testBelowOrEqualRuleHonorsCooldown() async {
        let recorder = Recorder()
        let engine = AlertEngine(
            rule: AlertRule(
                metricID: .diskFreeBytes,
                threshold: 50,
                durationSeconds: 1,
                isEnabled: true,
                comparison: .belowOrEqual
            ),
            cooldownSeconds: 10
        ) { _, _ in
            await recorder.hit()
        }

        let start = Date()

        await engine.process(samples: [
            MetricSample(metricID: .diskFreeBytes, timestamp: start, value: 10, unit: .bytes)
        ])
        await engine.process(samples: [
            MetricSample(metricID: .diskFreeBytes, timestamp: start.addingTimeInterval(2), value: 10, unit: .bytes)
        ])
        await engine.process(samples: [
            MetricSample(metricID: .diskFreeBytes, timestamp: start.addingTimeInterval(4), value: 10, unit: .bytes)
        ])

        let count = await recorder.value()
        XCTAssertEqual(count, 1)
    }
}
