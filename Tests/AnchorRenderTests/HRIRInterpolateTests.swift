import XCTest
@testable import AnchorRender

final class HRIRInterpolateTests: XCTestCase {

    // A 4-azimuth (90 deg step) by 3-elevation (90 deg step, -90..+90) table with
    // 2 taps, where every value encodes its own coordinates. That makes a wrong
    // index visible as a wrong number rather than as plausible audio.
    private let taps = 2
    private let azCount = 4
    private let elCount = 3

    private func makeTable() -> [Float] {
        var table = [Float](repeating: 0, count: taps * 2 * azCount * elCount)
        var el = 0
        while el < elCount {
            var az = 0
            while az < azCount {
                let base = ((el * azCount) + az) * 2 * taps
                table[base + 0] = Float(100 * el + az)          // left, tap 0
                table[base + 1] = Float(100 * el + az) + 0.5    // left, tap 1
                table[base + taps + 0] = Float(-(100 * el + az))
                table[base + taps + 1] = Float(-(100 * el + az)) - 0.5
                az += 1
            }
            el += 1
        }
        return table
    }

    private func weights(az: Float, el: Float) -> GridWeights {
        gridWeights(azimuthDeg: az, elevationDeg: el,
                    azCount: azCount, azStepDeg: 90,
                    elCount: elCount, elStepDeg: 90, elStartDeg: -90)
    }

    private func blend(az: Float, el: Float) -> [Float] {
        let table = makeTable()
        var out = [Float](repeating: .nan, count: 2 * taps)
        table.withUnsafeBufferPointer { t in
            out.withUnsafeMutableBufferPointer { o in
                blendHRIR(table: t.baseAddress!, taps: taps, azCount: azCount,
                          weights: weights(az: az, el: el), into: o.baseAddress!)
            }
        }
        return out
    }

    func testWeightsAlwaysSumToOne() {
        for az in stride(from: Float(0), to: 360, by: 7) {
            for el in stride(from: Float(-90), through: 90, by: 11) {
                let w = weights(az: az, el: el)
                XCTAssertEqual(w.w00 + w.w10 + w.w01 + w.w11, 1,
                               accuracy: 1e-5, "az \(az) el \(el)")
            }
        }
    }

    func testExactGridPointReturnsThatStoredHRIR() {
        // Azimuth 90 (index 1), elevation 0 (index 1 given start -90 step 90).
        let out = blend(az: 90, el: 0)
        XCTAssertEqual(out[0], 101, accuracy: 1e-5)
        XCTAssertEqual(out[1], 101.5, accuracy: 1e-5)
        XCTAssertEqual(out[2], -101, accuracy: 1e-5)
        XCTAssertEqual(out[3], -101.5, accuracy: 1e-5)
    }

    func testMidpointBetweenTwoAzimuthsIsTheirMean() {
        // Halfway between azimuth index 0 and 1 at elevation index 1.
        let out = blend(az: 45, el: 0)
        XCTAssertEqual(out[0], (100 + 101) / 2, accuracy: 1e-5)
        XCTAssertEqual(out[2], (-100 + -101) / 2, accuracy: 1e-5)
    }

    func testAzimuthWrapsFromLastCellToFirst() {
        // 315 deg sits halfway between azimuth index 3 and index 0. If the wrap
        // is missing this indexes cell 4, which is out of bounds.
        let w = weights(az: 315, el: 0)
        XCTAssertEqual(w.i0, 3)
        XCTAssertEqual(w.i1, 0, "azimuth must wrap, not clamp")
        XCTAssertEqual(w.w00 + w.w01, 0.5, accuracy: 1e-5)

        let out = blend(az: 315, el: 0)
        XCTAssertEqual(out[0], (103 + 100) / 2, accuracy: 1e-5)
    }

    func testElevationClampsAtThePolesRatherThanWrapping() {
        let top = weights(az: 0, el: 90)
        XCTAssertEqual(top.j0, elCount - 2, "must not index past the last row")
        XCTAssertEqual(top.j1, elCount - 1)
        XCTAssertEqual(top.w01 + top.w11, 1, accuracy: 1e-5,
                       "at the top pole all weight belongs to the top row")

        let bottom = weights(az: 0, el: -90)
        XCTAssertEqual(bottom.j0, 0)
        XCTAssertEqual(bottom.j1, 1)
        XCTAssertEqual(bottom.w00 + bottom.w10, 1, accuracy: 1e-5)
    }

    func testElevationBeyondThePoleIsClampedNotExtrapolated() {
        // A chain of rotations can hand us 91 degrees. Extrapolating would index
        // a row that does not exist.
        let w = weights(az: 0, el: 120)
        XCTAssertEqual(w.j1, elCount - 1)
        XCTAssertEqual(w.w01 + w.w11, 1, accuracy: 1e-5)
    }

    func testNegativeAzimuthIsWrappedBeforeIndexing() {
        let w = weights(az: -90, el: 0)
        XCTAssertEqual(w.i0, 3, "-90 deg is 270 deg")
        XCTAssertEqual(w.w00 + w.w01, 1, accuracy: 1e-5)
    }

    func testOffsetMatchesTheDocumentedLayout() {
        XCTAssertEqual(hrirOffset(azIndex: 0, elIndex: 0, azCount: 4, taps: 2), 0)
        XCTAssertEqual(hrirOffset(azIndex: 1, elIndex: 0, azCount: 4, taps: 2), 4)
        XCTAssertEqual(hrirOffset(azIndex: 0, elIndex: 1, azCount: 4, taps: 2), 16)
    }
}
