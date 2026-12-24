import XCTest
@testable import AnchorLatency

/// Hardware-free coverage for the soak's pure arithmetic, added in the Task 9
/// fix round (M4) specifically so this file could exist: `frameDifferential`
/// and `soakResult` were extracted out of `runSoak` so the drift fit and load
/// percentage — the numbers this task exists to publish — are testable
/// against a synthetic `PassthroughStats` and synthetic sample arrays, the
/// same way `computeLatencySeconds` and `reliabilityVerdict` are tested
/// without hardware. `runSoak` itself orchestrates a live `PassthroughEngine`
/// end to end and is not covered here, for the same accepted-gap reason
/// `LatencySweep.runOne` is not (see the task-8 report).
final class SoakTests: XCTestCase {

    private func stats(overruns: UInt64 = 0, underruns: UInt64 = 0,
                       framesIn: UInt64 = 0, framesOut: UInt64 = 0,
                       procCalls: UInt64 = 100, meanProcSeconds: Double = 0.0005,
                       maxProcSeconds: Double = 0.001, ringFillFrames: Int = 256) -> PassthroughStats {
        PassthroughStats(overruns: overruns, underruns: underruns,
                         framesIn: framesIn, framesOut: framesOut,
                         procCalls: procCalls, meanProcSeconds: meanProcSeconds,
                         maxProcSeconds: maxProcSeconds, ringFillFrames: ringFillFrames)
    }

    // MARK: - frameDifferential (Task 9 fix round 1, I1)

    func testFrameDifferentialPositiveWhenInputLeads() {
        XCTAssertEqual(frameDifferential(framesIn: 1000, framesOut: 900), 100)
    }

    func testFrameDifferentialNegativeWhenOutputLeadsWithoutTrapping() {
        // Guards the regression this branch was already bitten by once (Task
        // 1 review): `Int(framesIn - framesOut)` on `UInt64` operands
        // underflow-wraps before the conversion, and converting *that* to a
        // signed type traps. Converting each operand to a signed type first
        // must instead produce a genuine negative value, not a crash.
        XCTAssertEqual(frameDifferential(framesIn: 900, framesOut: 1000), -100)
    }

    func testFrameDifferentialZeroWhenEqual() {
        XCTAssertEqual(frameDifferential(framesIn: 500, framesOut: 500), 0)
    }

    // MARK: - soakResult: drift sign and magnitude (Task 9 fix round 1, I1)

    func testSoakResultPositiveDriftWhenInputRunsFast() {
        // Slope 4.41 frames/s at 44100 Hz is exactly 100 ppm — a clean number
        // that pins the ppm conversion itself, not just its sign.
        let times = [0.0, 1.0, 2.0, 3.0, 4.0]
        let diffs = [0.0, 4.41, 8.82, 13.23, 17.64]
        let result = soakResult(bufferFrames: 256, actualOutputBufferFrames: 256,
                                actualInputBufferFrames: 256, seconds: 4, sampleRate: 44100,
                                stats: stats(), safetyViolations: 0, safetyTrapOverflowed: false,
                                times: times, frameDifferentials: diffs)
        XCTAssertEqual(result.driftPPM ?? .nan, 100, accuracy: 1e-6)
    }

    func testSoakResultNegativeDriftWhenOutputRunsFast() {
        // The old ring-fill-based signal clamped at 0 on sustained underrun
        // (`ringRead` does not advance `readIndex` when starved) and could
        // never represent this half of the documented sign convention at
        // meaningful magnitude. This is exactly what I1 restores.
        let times = [0.0, 1.0, 2.0, 3.0, 4.0]
        let diffs = [0.0, -4.41, -8.82, -13.23, -17.64]
        let result = soakResult(bufferFrames: 256, actualOutputBufferFrames: 256,
                                actualInputBufferFrames: 256, seconds: 4, sampleRate: 44100,
                                stats: stats(), safetyViolations: 0, safetyTrapOverflowed: false,
                                times: times, frameDifferentials: diffs)
        XCTAssertEqual(result.driftPPM ?? .nan, -100, accuracy: 1e-6)
    }

    // MARK: - "not measured" is distinct from a measured zero (Task 9 fix round 1, I3)

    func testSoakResultDriftIsNilNotZeroWhenTooFewSamplesWereTaken() {
        // Reachable in practice from `soak --seconds 0`, which the CLI now
        // rejects before ever calling `runSoak` — but `soakResult` must still
        // be total, and must not fabricate a zero here either.
        let result = soakResult(bufferFrames: 256, actualOutputBufferFrames: 256,
                                actualInputBufferFrames: 256, seconds: 0, sampleRate: 44100,
                                stats: stats(), safetyViolations: 0, safetyTrapOverflowed: false,
                                times: [], frameDifferentials: [])
        XCTAssertNil(result.driftPPM)
    }

    func testSoakResultProcLoadPercentIsNilWhenTheActualBufferSizeCouldNotBeReadBack() {
        let result = soakResult(bufferFrames: 256, actualOutputBufferFrames: nil,
                                actualInputBufferFrames: 256, seconds: 4, sampleRate: 44100,
                                stats: stats(meanProcSeconds: 0.0005), safetyViolations: 0,
                                safetyTrapOverflowed: false, times: [0, 1], frameDifferentials: [0, 0])
        XCTAssertNil(result.procLoadPercent)
    }

    // MARK: - procLoadPercent uses the ACTUAL buffer size, not the request (Task 9 fix round 1, I2)

    func testSoakResultProcLoadPercentUsesTheActualOutputBufferSizeNotTheRequest() {
        // Requested 64 but the HAL clamped the output device to 512 — a row
        // that computed load% from the 64-frame request would silently
        // describe a configuration the hardware never actually ran.
        let meanProcSeconds = 0.0005
        let actualFrames: UInt32 = 512
        let sampleRate = 44100.0
        let result = soakResult(bufferFrames: 64, actualOutputBufferFrames: actualFrames,
                                actualInputBufferFrames: 64, seconds: 4, sampleRate: sampleRate,
                                stats: stats(meanProcSeconds: meanProcSeconds), safetyViolations: 0,
                                safetyTrapOverflowed: false, times: [0, 1], frameDifferentials: [0, 0])
        let expected = meanProcSeconds / (Double(actualFrames) / sampleRate) * 100
        XCTAssertEqual(result.procLoadPercent ?? .nan, expected, accuracy: 1e-9)
    }

    // MARK: - Pass-through fields

    func testSoakResultCarriesTheEngineCountersAndRequestUnchanged() {
        let s = stats(overruns: 3, underruns: 5, framesIn: 1000, framesOut: 990,
                      meanProcSeconds: 0.0004, maxProcSeconds: 0.0009)
        let result = soakResult(bufferFrames: 128, actualOutputBufferFrames: 128,
                                actualInputBufferFrames: 128, seconds: 10, sampleRate: 44100,
                                stats: s, safetyViolations: 2, safetyTrapOverflowed: true,
                                times: [0, 1], frameDifferentials: [0, 10])
        XCTAssertEqual(result.bufferFrames, 128)
        XCTAssertEqual(result.actualOutputBufferFrames, 128)
        XCTAssertEqual(result.actualInputBufferFrames, 128)
        XCTAssertEqual(result.seconds, 10)
        XCTAssertEqual(result.overruns, 3)
        XCTAssertEqual(result.underruns, 5)
        XCTAssertEqual(result.meanProcSeconds, 0.0004)
        XCTAssertEqual(result.maxProcSeconds, 0.0009)
        XCTAssertEqual(result.safetyViolations, 2)
        XCTAssertTrue(result.safetyTrapOverflowed)
    }
}
