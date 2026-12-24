import XCTest
@testable import AnchorRender

/// Physical sanity checks on the committed table. Every assertion here is a
/// property any correct HRIR set must have, so a failure means the converter
/// changed behaviour, not that a threshold needs loosening.
final class BundledTableTests: XCTestCase {

    private func loadTable() throws -> HRIRTable {
        let url = try XCTUnwrap(hrirResourceURL(),
                                "no .hrir resource is bundled; run tools/hrir-convert.py (Task 6)")
        return try HRIRTable(contentsOf: url)
    }

    private func hrir(_ table: HRIRTable, azimuthDeg: Float, elevationDeg: Float, ear: Int) -> [Float] {
        let header = table.header
        let azIndex = Int((azimuthDeg / header.azStepDeg).rounded()) % header.azCount
        let elIndex = Int(((elevationDeg - header.elStartDeg) / header.elStepDeg).rounded())
        let offset = hrirOffset(azIndex: azIndex, elIndex: elIndex,
                               azCount: header.azCount, taps: header.taps) + ear * header.taps
        return (0..<header.taps).map { table.payload[offset + $0] }
    }

    private func energyDB(_ h: [Float]) -> Float {
        10 * log10(h.reduce(Float(0)) { $0 + $1 * $1 } + 1e-20)
    }

    private func peakIndex(_ h: [Float]) -> Int {
        var best = 0
        var bestValue: Float = 0
        for i in 0..<h.count where abs(h[i]) > bestValue {
            bestValue = abs(h[i])
            best = i
        }
        return best
    }

    /// 129-tap Hann-windowed sinc low-pass at 1.5 kHz, for the ITD measurement
    /// below. Built here rather than pulled from a library so the test depends on
    /// nothing but arithmetic.
    private static let lowPassKernel: [Float] = {
        let taps = 129
        let cutoff = Float(1500) / 44100
        let middle = Float(taps - 1) / 2
        var kernel = [Float](repeating: 0, count: taps)
        var sum: Float = 0
        for i in 0..<taps {
            let x = Float(i) - middle
            let sinc = x == 0 ? 2 * cutoff : sin(2 * .pi * cutoff * x) / (.pi * x)
            let window = 0.5 - 0.5 * cos(2 * .pi * Float(i) / Float(taps - 1))
            kernel[i] = sinc * window
            sum += kernel[i]
        }
        return kernel.map { $0 / sum }
    }()

    private func lowPassed(_ h: [Float]) -> [Float] {
        let kernel = Self.lowPassKernel
        var out = [Float](repeating: 0, count: h.count + kernel.count - 1)
        for i in 0..<h.count where h[i] != 0 {
            for k in 0..<kernel.count {
                out[i + k] += h[i] * kernel[k]
            }
        }
        return out
    }

    /// Interaural time difference in seconds, right minus left, by cross-correlating
    /// the low-passed ears.
    ///
    /// **Deliberately not `peakIndex(right) - peakIndex(left)`.** At fully lateral
    /// directions the far ear is head-shadowed: its high frequencies are gone and
    /// the peak of |h| tracks smeared shadow energy rather than the arrival. On this
    /// table the peak method reads 884 µs where this reads 839 µs, and the peak
    /// method's error is one-sided — it passed the 900 µs bound below by 16 µs,
    /// less than one sample, purely because the regrid's neighbour averaging
    /// happened to smooth the extreme. This estimator instead reports ±839 µs,
    /// symmetric to the sample, which is what a head-shaped object must produce.
    /// `tools/hrir-convert.py`'s `interaural_delays` measures the same way, so the
    /// converter's check and this one cannot drift apart.
    ///
    /// The lag search is bounded to ±1 ms because no head is wider than that; an
    /// unbounded search can lock onto a late reflection-like lobe.
    private func interauralDelaySeconds(_ left: [Float], _ right: [Float]) -> Float {
        let l = lowPassed(left)
        let r = lowPassed(right)
        let maxLag = Int((0.001 * 44100).rounded())
        var bestLag = 0
        var bestValue: Float = -1
        for lag in -maxLag...maxLag {
            var sum: Float = 0
            for i in 0..<l.count {
                let j = i + lag
                if j >= 0 && j < r.count { sum += l[i] * r[j] }
            }
            if abs(sum) > bestValue {
                bestValue = abs(sum)
                bestLag = lag
            }
        }
        return Float(bestLag) / 44100
    }

    func testHeaderMatchesTheSpecifiedGeometry() throws {
        let table = try loadTable()
        XCTAssertEqual(table.header.version, 1)
        XCTAssertEqual(table.header.taps, 240)
        XCTAssertEqual(table.header.sampleRate, 44100)
        XCTAssertEqual(table.header.azCount, 180)
        XCTAssertEqual(table.header.azStepDeg, 2)
        XCTAssertEqual(table.header.elCount, 37)
        XCTAssertEqual(table.header.elStepDeg, 5)
        XCTAssertEqual(table.header.elStartDeg, -90)
        XCTAssertEqual(table.header.payloadBytes, 12_787_200)
        XCTAssertFalse(table.header.subject.isEmpty)
    }

    func testFrontalSourceIsLeftRightSymmetric() throws {
        let table = try loadTable()
        let left = energyDB(hrir(table, azimuthDeg: 0, elevationDeg: 0, ear: 0))
        let right = energyDB(hrir(table, azimuthDeg: 0, elevationDeg: 0, ear: 1))
        XCTAssertEqual(left, right, accuracy: 1.0,
                       "a source dead ahead must reach both ears within 1 dB")
    }

    /// Catches a mirrored azimuth convention, which is otherwise invisible: the
    /// table loads, the render works, and everything is left-right swapped.
    /// Azimuth 90 degrees is the listener's LEFT, because y = left.
    func testSourceAtNinetyDegreesIsLouderAndEarlierInTheLeftEar() throws {
        let table = try loadTable()
        let left = hrir(table, azimuthDeg: 90, elevationDeg: 0, ear: 0)
        let right = hrir(table, azimuthDeg: 90, elevationDeg: 0, ear: 1)

        XCTAssertGreaterThan(energyDB(left), energyDB(right) + 3,
                             "azimuth 90 is the LEFT side; the left ear must be at least 3 dB louder")
        XCTAssertLessThan(peakIndex(left), peakIndex(right),
                          "the near ear must also receive the direct sound earlier")
    }

    func testSourceAtTwoSeventyMirrorsNinety() throws {
        let table = try loadTable()
        let left = hrir(table, azimuthDeg: 270, elevationDeg: 0, ear: 0)
        let right = hrir(table, azimuthDeg: 270, elevationDeg: 0, ear: 1)
        XCTAssertGreaterThan(energyDB(right), energyDB(left) + 3,
                             "azimuth 270 is the RIGHT side")
        XCTAssertLessThan(peakIndex(right), peakIndex(left))
    }

    func testMaximumITDIsPhysicallyPlausible() throws {
        let table = try loadTable()
        var maxITDSeconds: Float = 0
        var az: Float = 0
        while az < 360 {
            let left = hrir(table, azimuthDeg: az, elevationDeg: 0, ear: 0)
            let right = hrir(table, azimuthDeg: az, elevationDeg: 0, ear: 1)
            maxITDSeconds = max(maxITDSeconds, abs(interauralDelaySeconds(left, right)))
            az += 2
        }
        // A human-scale head spans roughly 0.4 to 0.9 ms. Near zero means the
        // converter's delay handling collapsed; far above means it is inventing
        // delay that is not there.
        XCTAssertGreaterThan(maxITDSeconds, 0.0004,
                            "max ITD \(maxITDSeconds * 1000) ms is too small to be a real head")
        XCTAssertLessThan(maxITDSeconds, 0.0009,
                          "max ITD \(maxITDSeconds * 1000) ms exceeds any plausible head width")
    }

    func testNoDirectionIsSilentOrClipping() throws {
        let table = try loadTable()
        var worstQuiet: Float = .greatestFiniteMagnitude
        var worstLoud: Float = 0
        var index = 0
        while index < table.floatCount {
            let value = abs(table.payload[index])
            worstLoud = max(worstLoud, value)
            index += 1
        }
        var el: Float = -90
        while el <= 90 {
            var az: Float = 0
            while az < 360 {
                let peak = hrir(table, azimuthDeg: az, elevationDeg: el, ear: 0)
                    .reduce(Float(0)) { max($0, abs($1)) }
                worstQuiet = min(worstQuiet, peak)
                az += 2
            }
            el += 5
        }
        XCTAssertGreaterThan(worstQuiet, 0.001, "some direction has an effectively silent HRIR")
        XCTAssertLessThan(worstLoud, 4.0, "some HRIR sample is implausibly large")
    }
}
