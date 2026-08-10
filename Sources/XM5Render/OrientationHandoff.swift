import Darwin
import RTPrimitives

/// One orientation sample pair: the two most recent sensor readings and their
/// timestamps, in the handoff's own timebase. POD.
public struct OrientationSample {
    public let qPrev: Quaternion
    public let qNext: Quaternion
    public let tPrev: Float
    public let tNext: Float
}

/// Publishes head orientation from a control thread to an audio thread.
///
/// A slot is ten floats — two quaternions and their two timestamps — which is far
/// beyond any single atomic store, so three plain slots plus one atomic index gives
/// a wait-free reader: no retry, no spin, no lock, no allocation.
///
/// **Correctness rests on a rate argument, so it is stated rather than implied.**
/// The writer reuses a given slot only every third publish. At the sensor's ~25 Hz
/// that is 120 ms. The reader holds a slot for at most one audio buffer period —
/// 11.6 ms at 512 frames, the largest buffer size under consideration — so a slot
/// stays untouched for roughly ten reader periods after it is published.
///
/// **This is why interpolation runs on the audio thread rather than in a faster
/// publisher.** Republishing interpolated orientation at 60 Hz would cut the margin
/// to 4.3x, and at buffer rate to 1.5x. Carrying the pair instead keeps the writer
/// at the sensor's own rate and lets the reader interpolate as often as it likes.
/// Do not "simplify" this by publishing more frequently.
///
/// If the assumption ever breaks (a much faster sensor, a much smaller buffer),
/// replace this with a seqlock over the payload. `readOrientationSample`'s signature
/// does not change, so nothing downstream is affected.
///
/// **Single writer.** Calling either publish function from two threads at once is a
/// data race; this type provides no protection. Stage 2's `render` switches between
/// the keyboard and the sensor rather than running both.
///
/// `@unchecked Sendable` because the compiler cannot see that raw pointers are safe
/// here — they are, by construction: slots and index are fixed for the handoff's
/// lifetime and coordinated entirely through the atomic index.
public struct OrientationHandoff: @unchecked Sendable {
    public let slots: UnsafeMutablePointer<Float>   // 3 slots x 10 floats
    public let index: OpaquePointer                 // rt_atomic_u64
    /// Origin of the shared timebase, captured at construction. Subtracting it is
    /// what keeps `Float` timestamps viable: seconds since boot are millions,
    /// seconds since session start are thousands.
    public let originTicks: UInt64
    /// mach ticks -> seconds, resolved once so the audio thread only multiplies.
    public let ticksToSeconds: Double
}

/// Floats per slot: qPrev(4) + qNext(4) + tPrev(1) + tNext(1).
public let orientationSlotStride = 10

/// Main thread only — allocates.
public func makeOrientationHandoff() -> OrientationHandoff {
    let count = 3 * orientationSlotStride
    let slots = UnsafeMutablePointer<Float>.allocate(capacity: count)
    slots.initialize(repeating: 0, count: count)
    // Every slot starts as a pair of identity quaternions, so a reader that runs
    // before the first publish gets "no rotation" rather than an all-zero
    // quaternion, which would rotate every direction to the origin and render
    // silence.
    var slot = 0
    while slot < 3 {
        let base = slot * orientationSlotStride
        slots[base] = 1        // qPrev.w
        slots[base + 4] = 1    // qNext.w
        slot += 1
    }

    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    let ticksToSeconds = Double(info.numer) / Double(info.denom) * 1e-9

    return OrientationHandoff(slots: slots,
                              index: rt_atomic_alloc(0),
                              originTicks: mach_absolute_time(),
                              ticksToSeconds: ticksToSeconds)
}

/// Main thread only.
public func destroyOrientationHandoff(_ handoff: OrientationHandoff) {
    handoff.slots.deallocate()
    rt_atomic_free(handoff.index)
}

/// Seconds since the handoff was created, in the timebase both threads share.
/// Real-time safe: one `mach_absolute_time` and one multiply.
@inline(__always)
public func handoffSeconds(_ handoff: OrientationHandoff) -> Float {
    Float(Double(mach_absolute_time() &- handoff.originTicks) * handoff.ticksToSeconds)
}

/// Control thread only. Single producer.
@inline(__always)
public func publishOrientationPair(_ handoff: OrientationHandoff,
                                   _ qPrev: Quaternion, _ tPrev: Float,
                                   _ qNext: Quaternion, _ tNext: Float) {
    let next = (rt_atomic_load_relaxed(handoff.index) &+ 1) % 3
    let base = handoff.slots + Int(next) * orientationSlotStride
    base[0] = qPrev.w
    base[1] = qPrev.x
    base[2] = qPrev.y
    base[3] = qPrev.z
    base[4] = qNext.w
    base[5] = qNext.x
    base[6] = qNext.y
    base[7] = qNext.z
    base[8] = tPrev
    base[9] = tNext
    // Release: the ten plain writes above must be visible to any thread that
    // observes this index. Without the release they can be reordered after it.
    rt_atomic_store_release(handoff.index, next)
}

/// Control thread only. Publishes a single orientation as both endpoints, so
/// interpolation degenerates to a constant. This is the keyboard path.
@inline(__always)
public func publishOrientation(_ handoff: OrientationHandoff, _ q: Quaternion) {
    let now = handoffSeconds(handoff)
    publishOrientationPair(handoff, q, now, q, now)
}

/// Audio thread. Real-time safe: one acquire load and ten plain reads.
@inline(__always)
public func readOrientationSample(_ handoff: OrientationHandoff) -> OrientationSample {
    let slot = Int(rt_atomic_load_acquire(handoff.index))
    let base = handoff.slots + slot * orientationSlotStride
    return OrientationSample(
        qPrev: Quaternion(w: base[0], x: base[1], y: base[2], z: base[3]),
        qNext: Quaternion(w: base[4], x: base[5], y: base[6], z: base[7]),
        tPrev: base[8],
        tNext: base[9]
    )
}

/// Audio thread. The newest sample, with no interpolation.
///
/// `updateFilters` no longer calls this — it calls `readOrientationSample` itself and
/// passes the result to `interpolatedOrientation`, which is pure, so this function has
/// no production caller as of the audio-thread interpolation change. Kept because
/// Stage 1's tests still exercise it directly, and it remains a legitimate, cheaper
/// entry point for any hypothetical future caller that genuinely does not care about
/// smoothing.
@inline(__always)
public func readOrientation(_ handoff: OrientationHandoff) -> Quaternion {
    readOrientationSample(handoff).qNext
}
