import XCTest
@testable import PulseBarCore

final class NetworkProviderTests: XCTestCase {
    func testCounterResetProducesZeroRateInsteadOfUnsignedWraparoundSpike() {
        let rate = NetworkProvider.bytesPerSecond(
            current: 100,
            previous: 1_000,
            elapsed: 1
        )

        XCTAssertEqual(rate, 0)
    }

    func testIncreasingCounterProducesRate() {
        let rate = NetworkProvider.bytesPerSecond(
            current: 2_500,
            previous: 1_000,
            elapsed: 3
        )

        XCTAssertEqual(rate, 500)
    }

    func testAggregateRatesSumOnlyInterfacesWithValidPreviousCounters() {
        let previous = [
            "en0": NetworkProvider.InterfaceCounters(inBytes: 1_000, outBytes: 400),
            "en1": NetworkProvider.InterfaceCounters(inBytes: 5_000, outBytes: 2_000)
        ]
        let current = [
            "en0": NetworkProvider.InterfaceCounters(inBytes: 1_200, outBytes: 500),
            // en1 reset; its invalid delta must not suppress en0's valid traffic.
            "en1": NetworkProvider.InterfaceCounters(inBytes: 100, outBytes: 50),
            // A newly appeared interface has no interval delta yet.
            "utun4": NetworkProvider.InterfaceCounters(inBytes: 9_000, outBytes: 8_000)
        ]

        let rates = NetworkProvider.ratesByInterface(current: current, previous: previous, elapsed: 2)

        XCTAssertEqual(rates["en0"], NetworkProvider.InterfaceRates(inboundBytesPerSecond: 100, outboundBytesPerSecond: 50))
        XCTAssertEqual(rates["en1"], NetworkProvider.InterfaceRates(inboundBytesPerSecond: 0, outboundBytesPerSecond: 0))
        XCTAssertEqual(rates["utun4"], NetworkProvider.InterfaceRates(inboundBytesPerSecond: 0, outboundBytesPerSecond: 0))
        XCTAssertEqual(rates.values.reduce(0) { $0 + $1.inboundBytesPerSecond }, 100)
        XCTAssertEqual(rates.values.reduce(0) { $0 + $1.outboundBytesPerSecond }, 50)
    }
}
