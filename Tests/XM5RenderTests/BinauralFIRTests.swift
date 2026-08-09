import XCTest
import RTPrimitives
@testable import XM5Render

final class BinauralFIRTests: XCTestCase {

    private let taps = 4
    private let azCount = 4
    private let elCount = 3

    /// A table whose HRIR is the same everywhere: the left ear passes the signal
    /// through unchanged, the right ear delays it by one sample. Direction-
    /// independent on purpose — it isolates the FIR and crossfade arithmetic from
    /// the interpolation, which Task 4 already covers.
    private func makeUniformTable(left: [Float], right: [Float]) throws -> HRIRTable {
        var payload: [Float] = []
        for _ in 0..<(azCount * elCount) {
            payload.append(contentsOf: left)
            payload.append(contentsOf: right)
        }
        var hash: UInt64 = 0
        payload.withUnsafeBytes { hash = fnv1a64($0) }
        let header = HRIRTableHeader(
            version: HRIRFormat.version, taps: taps, sampleRate: 44100,
            azCount: azCount, azStepDeg: 90,
            elCount: elCount, elStepDeg: 90, elStartDeg: -90,
            subject: "UNIFORM", payloadBytes: UInt64(payload.count * 4),
            payloadHash: hash)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("uniform-\(UUID().uuidString).hrir")
        try encodeHRIRTable(header: header, payload: payload).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return try HRIRTable(contentsOf: url)
    }

    private func interleave(_ left: [Float], _ right: [Float]) -> [Float] {
        var out = [Float](repeating: 0, count: left.count * 2)
        for i in 0..<left.count {
            out[i * 2] = left[i]
            out[i * 2 + 1] = right[i]
        }
        return out
    }

    func testImpulseThroughAPassThroughFilterReproducesTheInput() throws {
        // Left ear filter = [1,0,0,0], right ear filter = [0,1,0,0].
        let table = try makeUniformTable(left: [1, 0, 0, 0], right: [0, 1, 0, 0])
        let handoff = makeOrientationHandoff()
        defer { destroyOrientationHandoff(handoff) }
        let state = makeBinauralState(table: table, handoff: handoff,
                                      sourceAzimuthsDeg: [0, 0], maxFrames: 8)
        defer { destroyBinauralState(state) }

        // Impulse in the left input channel only.
        let input = interleave([1, 0, 0, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0, 0, 0, 0])
        var output = [Float](repeating: .nan, count: 16)

        input.withUnsafeBufferPointer { inp in
            output.withUnsafeMutableBufferPointer { out in
                renderBinaural(state, inp.baseAddress!, out.baseAddress!, 8)
            }
        }

        // Source 0 (left channel) reaches the left ear undelayed and the right
        // ear one sample late. Source 1 (right channel) contributes nothing.
        XCTAssertEqual(output[0], 1, accuracy: 1e-6, "left ear, sample 0")
        XCTAssertEqual(output[1], 0, accuracy: 1e-6, "right ear, sample 0")
        XCTAssertEqual(output[3], 1, accuracy: 1e-6, "right ear, sample 1 is delayed")
        XCTAssertEqual(output[2], 0, accuracy: 1e-6, "left ear, sample 1")
    }

    func testMatchesANaiveReferenceConvolution() throws {
        let kernelL: [Float] = [0.5, -0.25, 0.125, 0.0625]
        let kernelR: [Float] = [-0.1, 0.2, -0.3, 0.4]
        let table = try makeUniformTable(left: kernelL, right: kernelR)
        let handoff = makeOrientationHandoff()
        defer { destroyOrientationHandoff(handoff) }
        let state = makeBinauralState(table: table, handoff: handoff,
                                      sourceAzimuthsDeg: [0, 0], maxFrames: 16)
        defer { destroyBinauralState(state) }

        let signalL: [Float] = (0..<16).map { sin(Float($0) * 0.7) }
        let signalR = [Float](repeating: 0, count: 16)
        let input = interleave(signalL, signalR)
        var output = [Float](repeating: .nan, count: 32)

        input.withUnsafeBufferPointer { inp in
            output.withUnsafeMutableBufferPointer { out in
                renderBinaural(state, inp.baseAddress!, out.baseAddress!, 16)
            }
        }

        // y[n] = sum_k h[k] * x[n-k], zero-padded before the block.
        func reference(_ x: [Float], _ h: [Float], _ n: Int) -> Float {
            var acc: Float = 0
            for k in 0..<h.count where n - k >= 0 {
                acc += h[k] * x[n - k]
            }
            return acc
        }
        for n in 0..<16 {
            XCTAssertEqual(output[n * 2], reference(signalL, kernelL, n),
                           accuracy: 1e-5, "left ear sample \(n)")
            XCTAssertEqual(output[n * 2 + 1], reference(signalL, kernelR, n),
                           accuracy: 1e-5, "right ear sample \(n)")
        }
    }

    func testHistoryCarriesAcrossBlockBoundaries() throws {
        // A four-tap filter means block N's output depends on the last three
        // samples of block N-1. Losing the history shows up here and nowhere else.
        let table = try makeUniformTable(left: [0, 0, 0, 1], right: [0, 0, 0, 1])
        let handoff = makeOrientationHandoff()
        defer { destroyOrientationHandoff(handoff) }
        let state = makeBinauralState(table: table, handoff: handoff,
                                      sourceAzimuthsDeg: [0, 0], maxFrames: 4)
        defer { destroyBinauralState(state) }

        var output = [Float](repeating: .nan, count: 8)
        // Block 1: impulse at sample 0.
        var input = interleave([1, 0, 0, 0], [0, 0, 0, 0])
        input.withUnsafeBufferPointer { inp in
            output.withUnsafeMutableBufferPointer { out in
                renderBinaural(state, inp.baseAddress!, out.baseAddress!, 4)
            }
        }
        // Filter is a pure 3-sample delay, so the impulse appears at sample 3.
        XCTAssertEqual(output[3 * 2], 1, accuracy: 1e-6)

        // Block 2: silence. Nothing should appear — the impulse already emerged.
        input = interleave([0, 0, 0, 0], [0, 0, 0, 0])
        input.withUnsafeBufferPointer { inp in
            output.withUnsafeMutableBufferPointer { out in
                renderBinaural(state, inp.baseAddress!, out.baseAddress!, 4)
            }
        }
        for n in 0..<4 {
            XCTAssertEqual(output[n * 2], 0, accuracy: 1e-6,
                           "block 2 sample \(n) must be silent")
        }
    }

    func testFrameCountAboveMaxYieldsSilenceAndIsCounted() throws {
        let table = try makeUniformTable(left: [1, 0, 0, 0], right: [1, 0, 0, 0])
        let handoff = makeOrientationHandoff()
        defer { destroyOrientationHandoff(handoff) }
        let state = makeBinauralState(table: table, handoff: handoff,
                                      sourceAzimuthsDeg: [0, 0], maxFrames: 4)
        defer { destroyBinauralState(state) }

        let input = interleave([1, 1, 1, 1, 1, 1, 1, 1], [1, 1, 1, 1, 1, 1, 1, 1])
        var output = [Float](repeating: 99, count: 16)
        input.withUnsafeBufferPointer { inp in
            output.withUnsafeMutableBufferPointer { out in
                renderBinaural(state, inp.baseAddress!, out.baseAddress!, 8)
            }
        }

        XCTAssertEqual(output, [Float](repeating: 0, count: 16),
                       "an oversized block must silence the output, never read past scratch")
        XCTAssertEqual(binauralFrameOverflows(state), 1)
    }

    func testBypassCopiesInputToOutputUntouched() throws {
        let table = try makeUniformTable(left: [9, 9, 9, 9], right: [9, 9, 9, 9])
        let handoff = makeOrientationHandoff()
        defer { destroyOrientationHandoff(handoff) }
        let state = makeBinauralState(table: table, handoff: handoff,
                                      sourceAzimuthsDeg: [0, 0], maxFrames: 4)
        defer { destroyBinauralState(state) }
        setBypass(state, true)

        let input = interleave([1, 2, 3, 4], [5, 6, 7, 8])
        var output = [Float](repeating: .nan, count: 8)
        input.withUnsafeBufferPointer { inp in
            output.withUnsafeMutableBufferPointer { out in
                renderBinaural(state, inp.baseAddress!, out.baseAddress!, 4)
            }
        }
        XCTAssertEqual(output, input)
    }

    func testIdenticalFiltersCrossfadeToUnity() throws {
        // The ramps must sum to exactly 1 at every sample. If they do not, a
        // steady state dips or swells across each buffer — a 172 Hz amplitude
        // ripple, which is the artefact the crossfade is supposed to prevent
        // rather than cause. Direction-independent table, so the filters really
        // are identical and any deviation is the ramp arithmetic.
        let table = try makeUniformTable(left: [1, 0, 0, 0], right: [1, 0, 0, 0])
        let handoff = makeOrientationHandoff()
        defer { destroyOrientationHandoff(handoff) }
        let state = makeBinauralState(table: table, handoff: handoff,
                                      sourceAzimuthsDeg: [0, 0], maxFrames: 8)
        defer { destroyBinauralState(state) }

        // With a direction-independent table the filter never actually changes,
        // so assert the invariant that makes the crossfade safe: a steady state
        // reproduces the input exactly, with no ramp artefact.
        let input = interleave([1, 1, 1, 1, 1, 1, 1, 1], [0, 0, 0, 0, 0, 0, 0, 0])
        var output = [Float](repeating: .nan, count: 16)
        input.withUnsafeBufferPointer { inp in
            output.withUnsafeMutableBufferPointer { out in
                renderBinaural(state, inp.baseAddress!, out.baseAddress!, 8)
            }
        }
        for n in 0..<8 {
            XCTAssertEqual(output[n * 2], 1, accuracy: 1e-6,
                           "identical filters must crossfade to unity at sample \(n)")
        }
    }

    func testInitialFiltersArePrimedSoTheFirstBlockDoesNotFadeIn() throws {
        // If `tapsPrevious` started as silence, the first buffer would ramp up
        // from nothing — an audible fade-in on every start.
        let table = try makeUniformTable(left: [1, 0, 0, 0], right: [1, 0, 0, 0])
        let handoff = makeOrientationHandoff()
        defer { destroyOrientationHandoff(handoff) }
        let state = makeBinauralState(table: table, handoff: handoff,
                                      sourceAzimuthsDeg: [0, 0], maxFrames: 4)
        defer { destroyBinauralState(state) }

        let input = interleave([1, 1, 1, 1], [0, 0, 0, 0])
        var output = [Float](repeating: .nan, count: 8)
        input.withUnsafeBufferPointer { inp in
            output.withUnsafeMutableBufferPointer { out in
                renderBinaural(state, inp.baseAddress!, out.baseAddress!, 4)
            }
        }
        XCTAssertEqual(output[0], 1, accuracy: 1e-6,
                       "the very first sample must already be at full level")
    }

    /// Stage 0 §2.3's reversal point, decided by measurement. If this fails, the
    /// render core moves to C — it was written in C's shape precisely so that
    /// port is mechanical.
    func testRenderPerformsNoAllocationOnTheAudioThread() throws {
        let table = try makeUniformTable(left: [0.5, 0.25, 0.125, 0.0625],
                                         right: [0.4, 0.3, 0.2, 0.1])
        let handoff = makeOrientationHandoff()
        defer { destroyOrientationHandoff(handoff) }
        let state = makeBinauralState(table: table, handoff: handoff,
                                      sourceAzimuthsDeg: [-30, 30], maxFrames: 256)
        defer { destroyBinauralState(state) }

        let input = [Float](repeating: 0.1, count: 512)
        var output = [Float](repeating: 0, count: 512)

        // Vary orientation so the interpolation, blend, reversal and crossfade
        // paths all run — a static orientation would leave most of the hot path
        // untested for allocation.
        rt_trap_install()
        rt_trap_reset()
        rt_trap_mark_current_thread_realtime()
        input.withUnsafeBufferPointer { inp in
            output.withUnsafeMutableBufferPointer { out in
                var i = 0
                while i < 500 {
                    let yaw = Float(i) * 0.01
                    publishOrientation(handoff, quaternionFromAxisAngle(0, 0, yaw))
                    renderBinaural(state, inp.baseAddress!, out.baseAddress!, 256)
                    i += 1
                }
            }
        }
        let violations = rt_trap_violation_count()
        let overflowed = rt_trap_overflowed()
        rt_trap_uninstall()

        XCTAssertFalse(overflowed, "trap thread table overflowed; the count may undercount")
        XCTAssertEqual(violations, 0,
                       "allocation on the audio thread — Stage 0 §2.3's reversal condition is met")
    }

    /// A table whose left-ear HRIR differs per azimuth, so the rendered output
    /// reveals which direction the renderer actually used.
    private func makeDirectionalTable() throws -> HRIRTable {
        var payload: [Float] = []
        for el in 0..<elCount {
            for az in 0..<azCount {
                // Left ear: an impulse scaled by azimuth index. Right ear: silence.
                payload.append(contentsOf: [Float(az + 1), 0, 0, 0])
                payload.append(contentsOf: [0, 0, 0, 0])
                _ = el
            }
        }
        var hash: UInt64 = 0
        payload.withUnsafeBytes { hash = fnv1a64($0) }
        let header = HRIRTableHeader(
            version: HRIRFormat.version, taps: taps, sampleRate: 44100,
            azCount: azCount, azStepDeg: 90,
            elCount: elCount, elStepDeg: 90, elStartDeg: -90,
            subject: "DIRECTIONAL", payloadBytes: UInt64(payload.count * 4),
            payloadHash: hash)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("directional-\(UUID().uuidString).hrir")
        try encodeHRIRTable(header: header, payload: payload).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return try HRIRTable(contentsOf: url)
    }

    /// Renders one block of constant input and returns the LAST left-ear sample.
    ///
    /// **The last sample, not the first, and constant input, not an impulse.**
    /// `renderBinaural` crossfades from the previous filter set to the current one
    /// across every block: `rampUp[0]` is 0, so sample 0 is weighted entirely to the
    /// orientation of the PREVIOUS call and reveals nothing about the orientation
    /// just published. Only the final sample, where `rampUp` reaches 1, is weighted
    /// entirely to the current one. Constant input keeps the convolution result
    /// steady across the block, so the ramp is the only thing that varies.
    private func renderSteadyState(_ state: UnsafeMutablePointer<BinauralState>) -> Float {
        let frames = 4
        let input = interleave([1, 1, 1, 1], [0, 0, 0, 0])
        var output = [Float](repeating: 0, count: frames * 2)
        input.withUnsafeBufferPointer { inp in
            output.withUnsafeMutableBufferPointer { out in
                renderBinaural(state, inp.baseAddress!, out.baseAddress!, frames)
            }
        }
        return output[(frames - 1) * 2]
    }

    func testOrientationIsInterpolatedBetweenTheTwoPublishedSamples() throws {
        let table = try makeDirectionalTable()
        let handoff = makeOrientationHandoff()
        defer { destroyOrientationHandoff(handoff) }
        let state = makeBinauralState(table: table, handoff: handoff,
                                      sourceAzimuthsDeg: [0, 0], maxFrames: 4)
        defer { destroyBinauralState(state) }

        // Publish a pair spanning a 180 degree yaw, timestamped so that "now" sits
        // in the middle of the interval. The rendered direction must therefore be
        // the halfway orientation, not either endpoint.
        let now = handoffSeconds(handoff)
        publishOrientationPair(handoff,
                               quaternionFromAxisAngle(0, 0, 0), now - 0.02,
                               quaternionFromAxisAngle(0, 0, .pi), now + 0.02)
        let interpolated = renderSteadyState(state)

        publishOrientationPair(handoff,
                               quaternionFromAxisAngle(0, 0, .pi / 2), now,
                               quaternionFromAxisAngle(0, 0, .pi / 2), now)
        let halfway = renderSteadyState(state)

        XCTAssertEqual(interpolated, halfway, accuracy: 0.35,
                       "mid-interval render must match the halfway orientation")
    }

    func testOrientationClampsAtTheNewestSampleRatherThanExtrapolating() throws {
        let table = try makeDirectionalTable()
        let handoff = makeOrientationHandoff()
        defer { destroyOrientationHandoff(handoff) }
        let state = makeBinauralState(table: table, handoff: handoff,
                                      sourceAzimuthsDeg: [0, 0], maxFrames: 4)
        defer { destroyBinauralState(state) }

        // An interval that ended well in the past. Extrapolation would keep
        // rotating; the design forbids it, so the result must equal the endpoint.
        let now = handoffSeconds(handoff)
        publishOrientationPair(handoff,
                               quaternionFromAxisAngle(0, 0, 0), now - 5.0,
                               quaternionFromAxisAngle(0, 0, .pi / 2), now - 4.0)
        let clamped = renderSteadyState(state)

        publishOrientationPair(handoff,
                               quaternionFromAxisAngle(0, 0, .pi / 2), now,
                               quaternionFromAxisAngle(0, 0, .pi / 2), now)
        let endpoint = renderSteadyState(state)

        XCTAssertEqual(clamped, endpoint, accuracy: 1e-4,
                       "past t_next the orientation must hold, never extrapolate")
    }

    func testZeroLengthIntervalDoesNotProduceNaN() throws {
        // tPrev == tNext happens on every keyboard publish and on the first sensor
        // report. A naive division here poisons every sample downstream.
        let table = try makeDirectionalTable()
        let handoff = makeOrientationHandoff()
        defer { destroyOrientationHandoff(handoff) }
        let state = makeBinauralState(table: table, handoff: handoff,
                                      sourceAzimuthsDeg: [0, 0], maxFrames: 4)
        defer { destroyBinauralState(state) }

        let now = handoffSeconds(handoff)
        let q = quaternionFromAxisAngle(0, 0, .pi / 3)
        publishOrientationPair(handoff, q, now, q, now)

        let value = renderSteadyState(state)
        XCTAssertFalse(value.isNaN, "a zero-length interval must not divide by zero")
    }
}
