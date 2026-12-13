import XCTest
@testable import PurrCoreCore

final class CounterRateTests: XCTestCase {
    func testConvertsCumulativeCountersToPerSecondRates() {
        var calculator = CounterRateCalculator()
        XCTAssertEqual(calculator.update(downloadTotal: 1_000, uploadTotal: 500, timestamp: 10), .zero)

        let rate = calculator.update(downloadTotal: 3_000, uploadTotal: 1_500, timestamp: 12)

        XCTAssertEqual(rate.downloadBytesPerSecond, 1_000)
        XCTAssertEqual(rate.uploadBytesPerSecond, 500)
    }

    func testCounterResetDoesNotCreateNegativeRate() {
        var calculator = CounterRateCalculator()
        _ = calculator.update(downloadTotal: 10_000, uploadTotal: 10_000, timestamp: 10)

        XCTAssertEqual(calculator.update(downloadTotal: 100, uploadTotal: 200, timestamp: 11), .zero)
    }

    func testFailureInvalidatesBaselineThenRecoveryReprimes() {
        var calculator = CounterRateCalculator()
        _ = calculator.update(downloadTotal: 100, uploadTotal: 200, timestamp: 1)
        XCTAssertEqual(calculator.update(downloadTotal: 200, uploadTotal: 300, timestamp: 2).downloadBytesPerSecond, 100)
        XCTAssertNil(calculator.update(totals: nil, timestamp: 3))
        XCTAssertNil(calculator.update(totals: (9_000_000, 8_000_000), timestamp: 4))
        let recovered = calculator.update(totals: (9_000_100, 8_000_200), timestamp: 5)
        XCTAssertEqual(recovered?.downloadBytesPerSecond, 100)
        XCTAssertEqual(recovered?.uploadBytesPerSecond, 200)
        XCTAssertNil(calculator.update(totals: (0, 0), timestamp: 6))
        XCTAssertNil(calculator.update(totals: (100, 100), timestamp: 6))
        XCTAssertEqual(calculator.update(totals: (100, 100), timestamp: 7), .zero)
    }
}
