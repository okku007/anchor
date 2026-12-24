import XCTest
import RTPrimitives
@testable import AnchorRender

final class BinauralFIRTests: XCTestCase {

    private let taps = 4
    private let azCount = 4
    private let elCount = 3

    /// Shared tail for building a test table: hash the payload, fill in the header,
    /// encode it to a temp file, and load it back. `makeUniformTable` and
    /// `makeDirectionalTable` differ only in how they build `payload`; everything
    /// from the hash to `HRIRTable(contentsOf:)` used to be duplicated between them.
    private func makeTable(subject: String, payload: [Float]) throws -> HRIRTable {
        var hash: UInt64 = 0
        payload.withUnsafeBytes { hash = fnv1a64($0) }
        let header = HRIRTableHeader(
            version: HRIRFormat.version, taps: taps, sampleRate: 44100,
            azCount: azCount, azStepDeg: 90,
            elCount: elCount, elStepDeg: 90, elStartDeg: -90,
            subject: subject, payloadBytes: UInt64(payload.count * 4),
            payloadHash: hash)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(subject.lowercased())-\(UUID().uuidString).hrir")
        try encodeHRIRTable(header: header, payload: payload).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return try HRIRTable(contentsOf: url)
    }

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
        return try makeTable(subject: "UNIFORM", payload: payload)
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

        // Publish a straddling pair — distinct qPrev/qNext with `now` placed so alpha
        // lands strictly inside (0, 1) — rather than `publishOrientation`'s
        // qPrev == qNext. The latter makes `slerp`'s cosine exactly 1, which returns
        // from the normalised-lerp fast path and never calls `acos` or `sin`, so it
        // never actually exercised the interpolation path this trap is supposed to
        // cover. Varying yaw across iterations additionally keeps blend, reversal and
        // crossfade running at a moving orientation, not just a fixed one.
        rt_trap_install()
        rt_trap_reset()
        rt_trap_mark_current_thread_realtime()
        input.withUnsafeBufferPointer { inp in
            output.withUnsafeMutableBufferPointer { out in
                var i = 0
                while i < 500 {
                    let yaw = Float(i) * 0.01
                    let now = handoffSeconds(handoff)
                    let span: Float = 0.02
                    publishOrientationPair(handoff,
                                           quaternionFromAxisAngle(0, 0, yaw), now - 1.5 * span,
                                           quaternionFromAxisAngle(0, 0, yaw + 0.5), now - 0.5 * span)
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
        for _ in 0..<elCount {
            for az in 0..<azCount {
                // Left ear: an impulse scaled by azimuth index. Right ear: silence.
                payload.append(contentsOf: [Float(az + 1), 0, 0, 0])
                payload.append(contentsOf: [0, 0, 0, 0])
            }
        }
        return try makeTable(subject: "DIRECTIONAL", payload: payload)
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

    /// Asserts two quaternions are the same *rotation*, tolerating the double cover:
    /// q and -q rotate identically, and a component-wise comparison that forgets this
    /// is how a passing test ends up asserting nothing.
    private func assertSameRotation(_ got: Quaternion, _ want: Quaternion,
                                    accuracy: Float = 1e-5,
                                    _ message: String = "",
                                    file: StaticString = #filePath, line: UInt = #line) {
        let dot = got.w * want.w + got.x * want.x + got.y * want.y + got.z * want.z
        XCTAssertEqual(abs(dot), 1, accuracy: accuracy, message, file: file, line: line)
    }

    /// The delay is the point: at `tNext` the render is still at the OLDER sample, and
    /// it arrives at the newer one a full interval later. Interpolating towards `now`
    /// instead would sit at `qNext` in all three of these checks.
    func testInterpolatorRendersOneReportIntervalBehindTheNewestSample() {
        let a = quaternionFromAxisAngle(0, 0, 0)
        let b = quaternionFromAxisAngle(0, 0, .pi / 2)
        let sample = OrientationSample(qPrev: a, qNext: b, tPrev: 1.00, tNext: 1.02)

        assertSameRotation(interpolatedOrientation(sample, 1.02), a,
                           "at tNext the render must still be at qPrev")
        assertSameRotation(interpolatedOrientation(sample, 1.03), slerp(a, b, 0.5),
                           "halfway through the following interval, halfway between")
        assertSameRotation(interpolatedOrientation(sample, 1.04), b,
                           "one interval after tNext the render reaches qNext")
    }

    /// THE no-extrapolation test. `now` sits three intervals past `tPrev`, so an
    /// unclamped alpha of 2 would yaw 180 degrees — a rotation distinct from both
    /// endpoints, and distinct from their negations, so the double cover cannot hide
    /// a missing clamp the way a 450-degree sweep would.
    func testInterpolatorHoldsTheNewestSampleRatherThanExtrapolating() {
        let a = quaternionFromAxisAngle(0, 0, 0)
        let b = quaternionFromAxisAngle(0, 0, .pi / 2)
        let sample = OrientationSample(qPrev: a, qNext: b, tPrev: 1.00, tNext: 1.02)

        let held = interpolatedOrientation(sample, 1.06)
        assertSameRotation(held, b, "past the newest sample the orientation holds")
        let extrapolated = slerp(a, b, 2)
        let dotWithExtrapolated: Float = held.w * extrapolated.w + held.x * extrapolated.x
            + held.y * extrapolated.y + held.z * extrapolated.z
        XCTAssertLessThan(abs(dotWithExtrapolated), 0.9,
                          "and it must NOT be the 180 degree extrapolation")
    }

    /// tPrev == tNext on every keyboard publish and on the first report after a
    /// connect. Without the 1e-6 guard this is 0/0 — NaN, which poisons every sample
    /// downstream. Calling the pure function lets `now` equal both stamps exactly,
    /// which is the only way to reach that division.
    func testInterpolatorAtAZeroLengthIntervalDoesNotDivideByZero() {
        let a = quaternionFromAxisAngle(0, 0, 0)
        let b = quaternionFromAxisAngle(0, 0, .pi / 2)
        let sample = OrientationSample(qPrev: a, qNext: b, tPrev: 1.00, tNext: 1.00)

        let q = interpolatedOrientation(sample, 1.00)
        XCTAssertFalse(q.w.isNaN || q.x.isNaN || q.y.isNaN || q.z.isNaN,
                       "a zero-length interval must not divide by zero")
        assertSameRotation(q, a, "and with no interval to sweep, it holds qPrev")
    }

    /// Proves the render path is actually wired to the interpolator, not just that the
    /// interpolator works. Publishes a 180 degree pair positioned so alpha lands at
    /// 0.5, and compares against a render of the halfway orientation itself.
    func testTheRenderPathUsesTheInterpolatedOrientation() throws {
        let table = try makeDirectionalTable()
        let handoff = makeOrientationHandoff()
        defer { destroyOrientationHandoff(handoff) }
        let state = makeBinauralState(table: table, handoff: handoff,
                                      sourceAzimuthsDeg: [0, 0], maxFrames: 4)
        defer { destroyBinauralState(state) }

        // tPrev = now - 0.03, span = 0.02, so raw = 1.5 - 1 = 0.5 at this instant.
        let now = handoffSeconds(handoff)
        let a = quaternionFromAxisAngle(0, 0, 0)
        let b = quaternionFromAxisAngle(0, 0, .pi)
        publishOrientationPair(handoff, a, now - 0.03, b, now - 0.01)
        let interpolated = renderSteadyState(state)

        let halfwayQ = slerp(a, b, 0.5)
        publishOrientationPair(handoff, halfwayQ, now, halfwayQ, now)
        let halfway = renderSteadyState(state)

        // The tolerance absorbs wall time elapsing between the publish and the render:
        // this table's gain moves one unit per 90 degrees over the 180 degree sweep, so
        // gain drifts 0.1 per millisecond, and 0.15 covers ~1.5 ms while still failing
        // the 1.0-unit gap that no interpolation at all would produce.
        XCTAssertEqual(interpolated, halfway, accuracy: 0.15,
                       "the render must use the interpolated orientation")
    }
}
