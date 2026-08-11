import Accelerate
import Darwin
import RTPrimitives

/// Plain-old-data render state.
///
/// Every stored property is a pointer, a scalar, or an opaque atomic handle.
/// Nothing here is reference-counted, so ARC has nothing to act on inside an
/// IOProc — the property Stage 0 §2.3 relies on the compiler to enforce rather
/// than the programmer to remember. **Do not add a class, closure, String, Array,
/// protocol existential, or optional-of-class property to this struct.**
public struct BinauralState {
    // Immutable view of the HRIR payload. The owning `HRIRTable` is a class and
    // must outlive this state; `makeBinauralState`'s caller guarantees that.
    let hrir: UnsafePointer<Float>
    let taps: Int
    let azCount: Int
    let elCount: Int
    let azStepDeg: Float
    let elStepDeg: Float
    let elStartDeg: Float

    let handoff: OrientationHandoff

    // Source directions in ROOM coordinates, 3 floats each.
    let sourceDirections: UnsafeMutablePointer<Float>
    let sourceCount: Int

    // Filters, layout [source][ear][taps], stored TIME-REVERSED (see render).
    let tapsCurrent: UnsafeMutablePointer<Float>
    let tapsPrevious: UnsafeMutablePointer<Float>

    // Interleaved stereo drained from the ring before de-interleaving. Owned
    // here rather than by PassthroughEngine so that everything the render path
    // touches is allocated and sized in one place.
    let scratchInput: UnsafeMutablePointer<Float>   // 2 * maxFrames

    // Per-source input history, `historyStride` floats each.
    let history: UnsafeMutablePointer<Float>
    let historyStride: Int
    let maxFrames: Int

    // Scratch. `block` holds one convolution result; `crossfaded` holds the
    // blend of two; `earAccum` sums every source's contribution per ear.
    let block: UnsafeMutablePointer<Float>        // maxFrames
    let crossfaded: UnsafeMutablePointer<Float>   // maxFrames
    let earAccum: UnsafeMutablePointer<Float>     // 2 * maxFrames

    // Crossfade ramps, valid for `rampFrames` frames.
    let rampUp: UnsafeMutablePointer<Float>
    let rampDown: UnsafeMutablePointer<Float>
    var rampFrames: Int

    let bypass: OpaquePointer
    let frameOverflows: OpaquePointer
    let filterChanges: OpaquePointer
}

/// Main thread only — allocates everything the audio thread will ever touch.
///
/// `table` must outlive the returned state: the state holds a raw pointer into
/// the table's payload and does not retain it.
public func makeBinauralState(table: HRIRTable,
                              handoff: OrientationHandoff,
                              sourceAzimuthsDeg: [Float],
                              maxFrames: Int) -> UnsafeMutablePointer<BinauralState> {
    precondition(maxFrames > 0, "maxFrames must be positive")
    precondition(sourceAzimuthsDeg.count == 2,
                 "Stage 1 renders exactly two sources, one per input channel")

    let taps = table.header.taps
    let sourceCount = sourceAzimuthsDeg.count
    let filterFloats = sourceCount * 2 * taps
    let historyStride = taps - 1 + maxFrames

    let directions = UnsafeMutablePointer<Float>.allocate(capacity: sourceCount * 3)
    var s = 0
    while s < sourceCount {
        let d = direction(azimuthDeg: sourceAzimuthsDeg[s], elevationDeg: 0)
        directions[s * 3 + 0] = d.x
        directions[s * 3 + 1] = d.y
        directions[s * 3 + 2] = d.z
        s += 1
    }

    let current = UnsafeMutablePointer<Float>.allocate(capacity: filterFloats)
    current.initialize(repeating: 0, count: filterFloats)
    let previous = UnsafeMutablePointer<Float>.allocate(capacity: filterFloats)
    previous.initialize(repeating: 0, count: filterFloats)

    let scratchInput = UnsafeMutablePointer<Float>.allocate(capacity: 2 * maxFrames)
    scratchInput.initialize(repeating: 0, count: 2 * maxFrames)

    let history = UnsafeMutablePointer<Float>.allocate(capacity: sourceCount * historyStride)
    history.initialize(repeating: 0, count: sourceCount * historyStride)

    let block = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
    block.initialize(repeating: 0, count: maxFrames)
    let crossfaded = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
    crossfaded.initialize(repeating: 0, count: maxFrames)
    let earAccum = UnsafeMutablePointer<Float>.allocate(capacity: 2 * maxFrames)
    earAccum.initialize(repeating: 0, count: 2 * maxFrames)

    let rampUp = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
    let rampDown = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
    rampUp.initialize(repeating: 0, count: maxFrames)
    rampDown.initialize(repeating: 0, count: maxFrames)

    let state = UnsafeMutablePointer<BinauralState>.allocate(capacity: 1)
    state.initialize(to: BinauralState(
        hrir: UnsafePointer(table.payload),
        taps: taps,
        azCount: table.header.azCount,
        elCount: table.header.elCount,
        azStepDeg: table.header.azStepDeg,
        elStepDeg: table.header.elStepDeg,
        elStartDeg: table.header.elStartDeg,
        handoff: handoff,
        sourceDirections: directions,
        sourceCount: sourceCount,
        tapsCurrent: current,
        tapsPrevious: previous,
        scratchInput: scratchInput,
        history: history,
        historyStride: historyStride,
        maxFrames: maxFrames,
        block: block,
        crossfaded: crossfaded,
        earAccum: earAccum,
        rampUp: rampUp,
        rampDown: rampDown,
        rampFrames: 0,
        bypass: rt_atomic_alloc(0),
        frameOverflows: rt_atomic_alloc(0),
        filterChanges: rt_atomic_alloc(0)
    ))

    // Prime both filter sets for the starting orientation. Leaving `tapsPrevious`
    // as silence would make the first buffer ramp up from nothing — an audible
    // fade-in on every start.
    updateFilters(state)
    _ = memcpy(previous, current, filterFloats * 4)
    return state
}

/// Main thread only.
public func destroyBinauralState(_ state: UnsafeMutablePointer<BinauralState>) {
    let s = state.pointee
    s.sourceDirections.deallocate()
    s.tapsCurrent.deallocate()
    s.tapsPrevious.deallocate()
    s.scratchInput.deallocate()
    s.history.deallocate()
    s.block.deallocate()
    s.crossfaded.deallocate()
    s.earAccum.deallocate()
    s.rampUp.deallocate()
    s.rampDown.deallocate()
    rt_atomic_free(s.bypass)
    rt_atomic_free(s.frameOverflows)
    rt_atomic_free(s.filterChanges)
    state.deinitialize(count: 1)
    state.deallocate()
}

/// Control thread. Elevation is accepted so the caller can tilt sources; Stage 1's
/// CLI passes 0.
public func setSourceAzimuth(_ state: UnsafeMutablePointer<BinauralState>,
                             _ index: Int,
                             _ azimuthDeg: Float,
                             _ elevationDeg: Float) {
    let s = state.pointee
    precondition(index >= 0 && index < s.sourceCount)
    let d = direction(azimuthDeg: azimuthDeg, elevationDeg: elevationDeg)
    // Three plain float stores. The audio thread may observe a partially updated
    // direction for one buffer, which moves a source by a fraction of a degree
    // for 5.8 ms and is inaudible; a lock here would be far worse.
    s.sourceDirections[index * 3 + 0] = d.x
    s.sourceDirections[index * 3 + 1] = d.y
    s.sourceDirections[index * 3 + 2] = d.z
}

public func setBypass(_ state: UnsafeMutablePointer<BinauralState>, _ on: Bool) {
    rt_atomic_store_release(state.pointee.bypass, on ? 1 : 0)
}

public func binauralFrameOverflows(_ state: UnsafeMutablePointer<BinauralState>) -> UInt64 {
    rt_atomic_load_relaxed(state.pointee.frameOverflows)
}

public func binauralFilterChanges(_ state: UnsafeMutablePointer<BinauralState>) -> UInt64 {
    rt_atomic_load_relaxed(state.pointee.filterChanges)
}

/// The interleaved-stereo scratch the caller drains the ring into before calling
/// `renderBinaural`. Sized `2 * maxFrames`; audio thread use only.
@inline(__always)
public func binauralInputScratch(_ state: UnsafeMutablePointer<BinauralState>)
    -> UnsafeMutablePointer<Float> {
    state.pointee.scratchInput
}

/// The orientation to render right now: a SLERP between the two most recent samples,
/// evaluated one report interval *behind* the newest of them.
///
/// **The `- 1` is the whole reason this smooths anything.** The publisher stamps
/// `tNext` when a report arrives, so every audio-thread read happens after that
/// instant. Interpolating towards `now` would therefore clamp to 1 on every single
/// block and step at sensor rate — exactly the behaviour this function exists to
/// remove, and invisibly, because the clamp turns it into a silent no-op rather than
/// a NaN or a failing test. Targeting `now - span` instead sweeps `alpha` from 0 to 1
/// across the window between reports.
///
/// The cost is one report interval of tracking lag — 40 ms at the sensor's 25 Hz.
/// Stage 1 measured +160 ms as undetectable by ear, so that is affordable. Predicting
/// forward instead would cost nothing in lag but overshoots on every direction
/// reversal, which IS audible.
///
/// `alpha` clamps to 1: past the newest sample the orientation holds and never
/// extrapolates, which is also what covers a dropout, where `now` runs far beyond
/// `tNext`.
///
/// The `max(..., 1e-6)` guard matters: `tPrev == tNext` on every keyboard publish and
/// on the first report after a connect. With a zero span the raw quotient is 0/0 —
/// NaN, which would poison every sample downstream.
///
/// Real-time safe: scalars and libm only. Pure, so it is testable without rendering
/// a block.
@inline(__always)
public func interpolatedOrientation(_ sample: OrientationSample, _ now: Float) -> Quaternion {
    let span = max(sample.tNext - sample.tPrev, 1e-6)
    let raw = (now - sample.tPrev) / span - 1
    let alpha = min(max(raw, 0), 1)
    return slerp(sample.qPrev, sample.qNext, alpha)
}

/// Recomputes `tapsCurrent` for the current orientation and source directions.
///
/// Filters are stored **time-reversed** so that `vDSP_dotpr` over a forward
/// history window computes convolution rather than correlation. `blendHRIR`
/// writes natural order; `vDSP_vrvrs` flips it in place, 240 floats per ear.
@inline(__always)
func updateFilters(_ state: UnsafeMutablePointer<BinauralState>) {
    let s = state.pointee
    let q = interpolatedOrientation(readOrientationSample(s.handoff),
                                    handoffSeconds(s.handoff))
    let n = vDSP_Length(s.taps)

    var source = 0
    while source < s.sourceCount {
        let d = Vector3(x: s.sourceDirections[source * 3 + 0],
                        y: s.sourceDirections[source * 3 + 1],
                        z: s.sourceDirections[source * 3 + 2])
        // BUILD_SPEC §3.4 — conjugate on the left; the world counter-rotates.
        let (az, el) = angles(rotateIntoHead(q, d))
        let weights = gridWeights(azimuthDeg: az, elevationDeg: el,
                                  azCount: s.azCount, azStepDeg: s.azStepDeg,
                                  elCount: s.elCount, elStepDeg: s.elStepDeg,
                                  elStartDeg: s.elStartDeg)
        let destination = s.tapsCurrent + source * 2 * s.taps
        blendHRIR(table: s.hrir, taps: s.taps, azCount: s.azCount,
                  weights: weights, into: destination)
        vDSP_vrvrs(destination, 1, n)
        vDSP_vrvrs(destination + s.taps, 1, n)
        source += 1
    }
}

/// Audio thread. Real-time safe: pointers, scalars, libm, `memcpy`/`memmove`, vDSP.
///
/// `input` and `output` are interleaved stereo of `frames` frames. Input channel 0
/// drives source 0, channel 1 drives source 1; every source contributes to both
/// ears, which is the four-filter structure BUILD_SPEC §5 Stage 1 item 4 describes.
public func renderBinaural(_ state: UnsafeMutablePointer<BinauralState>,
                           _ input: UnsafePointer<Float>,
                           _ output: UnsafeMutablePointer<Float>,
                           _ frames: Int) {
    let s = state.pointee

    // Never read or write past preallocated scratch. Silence is the safe answer;
    // the counter is what makes the event visible afterwards.
    if frames > s.maxFrames || frames <= 0 {
        if frames > 0 {
            memset(output, 0, frames * 2 * MemoryLayout<Float>.size)
        }
        rt_atomic_add_relaxed(s.frameOverflows, 1)
        return
    }

    if rt_atomic_load_acquire(s.bypass) != 0 {
        _ = memcpy(output, input, frames * 2 * MemoryLayout<Float>.size)
        return
    }

    let taps = s.taps
    let filterFloats = s.sourceCount * 2 * taps
    let n = vDSP_Length(frames)

    // Keep the previous filter set, then recompute the current one.
    _ = memcpy(s.tapsPrevious, s.tapsCurrent, filterFloats * MemoryLayout<Float>.size)
    updateFilters(state)
    rt_atomic_add_relaxed(s.filterChanges, 1)

    // Regenerate the ramps if the buffer size changed. `vDSP_vramp` is
    // allocation-free, and CoreAudio can hand us a short block at any time.
    if state.pointee.rampFrames != frames {
        var start: Float = 0
        var step = frames > 1 ? 1 / Float(frames - 1) : 1
        vDSP_vramp(&start, &step, s.rampUp, 1, n)
        var one: Float = -1
        vDSP_vsmul(s.rampUp, 1, &one, s.rampDown, 1, n)
        var bias: Float = 1
        vDSP_vsadd(s.rampDown, 1, &bias, s.rampDown, 1, n)
        state.pointee.rampFrames = frames
    }

    memset(s.earAccum, 0, 2 * frames * MemoryLayout<Float>.size)
    var one: Float = 1

    var source = 0
    while source < s.sourceCount {
        let historyBase = s.history + source * s.historyStride
        // De-interleave this source's channel into the history's append region.
        vDSP_vsmul(input + source, 2, &one, historyBase + (taps - 1), 1, n)

        var ear = 0
        while ear < 2 {
            let filterOffset = source * 2 * taps + ear * taps
            let previousFilter = s.tapsPrevious + filterOffset
            let currentFilter = s.tapsCurrent + filterOffset

            // Previous filter into `crossfaded`, scaled by the down-ramp.
            var i = 0
            while i < frames {
                vDSP_dotpr(historyBase + i, 1, previousFilter, 1,
                           s.crossfaded + i, vDSP_Length(taps))
                i += 1
            }
            vDSP_vmul(s.crossfaded, 1, s.rampDown, 1, s.crossfaded, 1, n)

            // Current filter into `block`, then blend with the up-ramp.
            i = 0
            while i < frames {
                vDSP_dotpr(historyBase + i, 1, currentFilter, 1,
                           s.block + i, vDSP_Length(taps))
                i += 1
            }
            // crossfaded = block * rampUp + crossfaded
            vDSP_vma(s.block, 1, s.rampUp, 1, s.crossfaded, 1, s.crossfaded, 1, n)

            let accum = s.earAccum + ear * frames
            vDSP_vadd(accum, 1, s.crossfaded, 1, accum, 1, n)
            ear += 1
        }

        // Slide the newest `taps - 1` samples to the front for the next block.
        _ = memmove(historyBase, historyBase + frames,
                    (taps - 1) * MemoryLayout<Float>.size)
        source += 1
    }

    // Interleave the two ear accumulators into the output buffer.
    vDSP_vsmul(s.earAccum, 1, &one, output, 2, n)
    vDSP_vsmul(s.earAccum + frames, 1, &one, output + 1, 2, n)
}
