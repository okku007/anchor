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

    // MARK: - consensusCount (the agreement primitive behind the dispersion gate)

    func testConsensusCountOfEmptyInputIsZero() {
        XCTAssertEqual(consensusCount([], relativeTolerance: 0.1), 0)
    }

    func testConsensusCountOfIdenticalValuesIsAllOfThem() {
        XCTAssertEqual(consensusCount([5, 5, 5, 5], relativeTolerance: 0.1), 4)
    }

    func testConsensusCountExcludesAValueOutsideTheTolerance() {
        // 100 ± 10% is [90, 110]: 95 and 104 agree with 100, 200 does not.
        XCTAssertEqual(consensusCount([100, 95, 104, 200], relativeTolerance: 0.1), 3)
    }

    func testConsensusCountToleranceScalesWithTheCentre() {
        // The same absolute gap of 40 agrees at 1000 (±50) and does not at
        // 10 (±0.5). A fixed absolute tolerance could not do both, and a
        // latency sweep needs the tolerance to mean the same thing at 180 ms
        // as at 900 ms.
        XCTAssertEqual(consensusCount([1000, 1040], relativeTolerance: 0.05), 2)
        XCTAssertEqual(consensusCount([10, 50], relativeTolerance: 0.05), 1)
    }

    func testConsensusCountReturnsTheLargestClusterNotTheFirstOne() {
        // A "walk the values and stop at the first cluster" implementation
        // returns 2 here. The count must be the best cluster anywhere in the
        // sample, because the gate's whole point is that it must not assume
        // any particular centre is the right one.
        let values = [1.0, 1.02, 100.0, 101.0, 102.0]
        XCTAssertEqual(consensusCount(values, relativeTolerance: 0.05), 3)
    }

    func testConsensusCountMatchesNonPositiveValuesExactly() {
        // A relative window around 0 or a negative number is meaningless, so
        // such a centre only matches its own exact value. Unreachable from the
        // sweep (`computeLatencySeconds` rejects any latency <= 0) but the
        // function must still be total.
        XCTAssertEqual(consensusCount([0, 0, 5], relativeTolerance: 0.5), 2)
    }
}
