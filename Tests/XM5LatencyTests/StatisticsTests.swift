import XCTest
@testable import XM5Latency

final class StatisticsTests: XCTestCase {

    func testMedianOfOddCount() {
        let stats = statistics([3, 1, 2])
        XCTAssertEqual(stats?.median, 2)
    }

    func testMedianOfEvenCountAveragesTheMiddlePair() {
        let stats = statistics([4, 1, 3, 2])
        XCTAssertEqual(stats?.median, 2.5)
    }

    func testMedianIgnoresASingleOutlier() {
        // The reason the report leads with median rather than mean: one
        // mis-correlated trial must not move the headline figure.
        let clean = statistics([0.18, 0.18, 0.19, 0.18, 0.19])!
        let withOutlier = statistics([0.18, 0.18, 0.19, 0.18, 9.99])!
        XCTAssertEqual(clean.median, withOutlier.median, accuracy: 0.005)
    }

    func testMinimumAndMaximum() {
        let stats = statistics([5, 2, 9, 1])!
        XCTAssertEqual(stats.minimum, 1)
        XCTAssertEqual(stats.maximum, 9)
    }

    func testStandardDeviationOfConstantSeriesIsZero() {
        XCTAssertEqual(statistics([7, 7, 7, 7])!.standardDeviation, 0, accuracy: 1e-12)
    }

    func testStandardDeviationMatchesKnownValue() {
        // Population standard deviation of [2,4,4,4,5,5,7,9] is exactly 2.
        XCTAssertEqual(statistics([2, 4, 4, 4, 5, 5, 7, 9])!.standardDeviation,
                       2, accuracy: 1e-9)
    }

    func testSampleCountIsReported() {
        XCTAssertEqual(statistics([1, 2, 3])!.sampleCount, 3)
    }

    func testEmptyInputReturnsNil() {
        XCTAssertNil(statistics([]))
    }
}
