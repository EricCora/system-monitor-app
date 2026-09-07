import XCTest
@testable import PulseBarCore

final class DiskProviderTests: XCTestCase {
    func testParsesSMARTStatusCode() {
        let verifiedOutput = """
        Device Identifier: disk3s1
        SMART Status: Verified
        """

        let failingOutput = """
        Device Identifier: disk3s1
        SMART Status: Failing
        """

        let unsupportedOutput = """
        Device Identifier: disk3s1
        SMART Status: Not Supported
        """

        XCTAssertEqual(DiskProvider.parseSMARTStatusCode(from: verifiedOutput), 1)
        XCTAssertEqual(DiskProvider.parseSMARTStatusCode(from: failingOutput), -1)
        XCTAssertEqual(DiskProvider.parseSMARTStatusCode(from: unsupportedOutput), 0)
    }

    func testParsesIOKitStatisticsCounters() {
        let statistics: [String: Any] = [
            "Bytes (Read)": NSNumber(value: 1_000),
            "Bytes (Write)": NSNumber(value: 2_000)
        ]

        let parsed = DiskProvider.parseIOKitStatistics(statistics)
        XCTAssertEqual(parsed?.readBytes, 1_000)
        XCTAssertEqual(parsed?.writeBytes, 2_000)
    }

    func testParseByteCounterHandlesNumericTypes() {
        XCTAssertEqual(DiskProvider.parseByteCounter(NSNumber(value: 44)), 44)
        XCTAssertEqual(DiskProvider.parseByteCounter(UInt64(99)), 99)
        XCTAssertEqual(DiskProvider.parseByteCounter("123"), 123)
        XCTAssertNil(DiskProvider.parseByteCounter(nil))
    }

    func testByteRatesIgnoreNewRemovedAndResetDevicesWithoutUnsignedSpikes() {
        let previous = [
            "disk-a": DiskProvider.DeviceByteCounters(readBytes: 1_000, writeBytes: 500),
            "disk-removed": DiskProvider.DeviceByteCounters(readBytes: 10_000, writeBytes: 10_000),
            "disk-reset": DiskProvider.DeviceByteCounters(readBytes: 8_000, writeBytes: 8_000)
        ]
        let current = [
            "disk-a": DiskProvider.DeviceByteCounters(readBytes: 1_400, writeBytes: 700),
            // A newly attached device has no interval delta yet.
            "disk-new": DiskProvider.DeviceByteCounters(readBytes: 9_000, writeBytes: 9_000),
            // A counter reset must contribute zero, not a wrapped UInt64 delta.
            "disk-reset": DiskProvider.DeviceByteCounters(readBytes: 100, writeBytes: 200)
        ]

        let rates = DiskProvider.byteRates(current: current, previous: previous, elapsed: 2)

        XCTAssertEqual(rates.readBytesPerSecond, 200)
        XCTAssertEqual(rates.writeBytesPerSecond, 100)
    }

    func testByteRatesTrackReadAndWriteCountersIndependently() {
        let previous = [
            "disk-a": DiskProvider.DeviceByteCounters(readBytes: 1_000, writeBytes: 1_000)
        ]
        let current = [
            // Read reset, write counter continued.
            "disk-a": DiskProvider.DeviceByteCounters(readBytes: 100, writeBytes: 1_400)
        ]

        let rates = DiskProvider.byteRates(current: current, previous: previous, elapsed: 2)

        XCTAssertEqual(rates.readBytesPerSecond, 0)
        XCTAssertEqual(rates.writeBytesPerSecond, 200)
    }
}
