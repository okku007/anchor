import Darwin
import RTPrimitives

/// Publishes head orientation from a control thread to an audio thread.
///
/// A quaternion is 128 bits and the available atomic cell is 64, so a single
/// atomic store is impossible. Three plain slots plus one atomic index gives a
/// wait-free reader: no retry, no spin, no lock, no allocation.
///
/// **Correctness rests on a rate argument, so it is stated rather than implied.**
/// The writer reuses a given slot only every third publish. At the design rate of
/// 25 Hz that is 120 ms. The reader holds a slot for at most one audio buffer
/// period — 11.6 ms at 512 frames, the largest buffer size under consideration —
/// so a slot stays untouched for roughly ten reader periods after it is
/// published. Tearing would require the writer to speed up about tenfold or the
/// audio thread to overrun its own deadline by the same factor, and in the latter
/// case there is already a dropout to explain.
///
/// If that assumption ever breaks (a faster sensor, a much smaller buffer),
/// replace this with a seqlock over two 64-bit cells. `readOrientation`'s
/// signature does not change, so nothing downstream is affected.
///
/// `@unchecked Sendable` because the compiler cannot see that raw pointers
/// are safe here — they are, by construction: both the slots and index are
/// fixed for the handoff's lifetime and accessed only through the atomic
/// index, so the producer thread (writing to `publishOrientation`) and the
/// consumer thread (reading from `readOrientation`) never race on the same
/// element. Calling `publishOrientation` from more than one thread is a
/// data race; this type provides no protection against it.
public struct OrientationHandoff: @unchecked Sendable {
    public let slots: UnsafeMutablePointer<Float>   // 3 slots x 4 components
    public let index: OpaquePointer                 // rt_atomic_u64
}

/// Main thread only — allocates.
public func makeOrientationHandoff() -> OrientationHandoff {
    let slots = UnsafeMutablePointer<Float>.allocate(capacity: 12)
    slots.initialize(repeating: 0, count: 12)
    // Every slot starts as the identity quaternion, so a reader that runs before
    // the first publish gets "no rotation" rather than an all-zero quaternion,
    // which would rotate every direction to the origin and render silence.
    var slot = 0
    while slot < 3 {
        slots[slot * 4] = 1
        slot += 1
    }
    return OrientationHandoff(slots: slots, index: rt_atomic_alloc(0))
}

/// Main thread only.
public func destroyOrientationHandoff(_ handoff: OrientationHandoff) {
    handoff.slots.deallocate()
    rt_atomic_free(handoff.index)
}

/// Control thread only. Single producer — this is not safe to call from two
/// threads at once, and nothing in the design does.
@inline(__always)
public func publishOrientation(_ handoff: OrientationHandoff, _ q: Quaternion) {
    let next = (rt_atomic_load_relaxed(handoff.index) &+ 1) % 3
    let base = handoff.slots + Int(next) * 4
    base[0] = q.w
    base[1] = q.x
    base[2] = q.y
    base[3] = q.z
    // Release: the four plain writes above must be visible to any thread that
    // observes this index. Without the release they can be reordered after it.
    rt_atomic_store_release(handoff.index, next)
}

/// Audio thread. Real-time safe: one acquire load and four plain reads.
@inline(__always)
public func readOrientation(_ handoff: OrientationHandoff) -> Quaternion {
    let slot = Int(rt_atomic_load_acquire(handoff.index))
    let base = handoff.slots + slot * 4
    return Quaternion(w: base[0], x: base[1], y: base[2], z: base[3])
}
