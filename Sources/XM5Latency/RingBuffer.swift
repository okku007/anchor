import Darwin
import RTPrimitives

/// Lock-free single-producer / single-consumer ring of interleaved Float32
/// frames.
///
/// This is a plain-old-data struct: every stored property is a pointer or an
/// integer, and none of them is reference-counted. That is what makes it safe
/// to reach from an `@convention(c)` IOProc — there is nothing here for ARC to
/// act on. Do not add a class, closure, String, or Array property.
///
/// `@unchecked Sendable` because the compiler cannot see that raw pointers
/// are safe here — they are, by construction: `storage` is fixed for the
/// ring's lifetime and only ever indexed via the atomically-published
/// read/write cursors, so the producer and consumer threads never race on
/// the same element.
public struct RingBuffer: @unchecked Sendable {
    public let storage: UnsafeMutablePointer<Float>
    public let capacityFrames: Int
    public let channels: Int
    public let mask: UInt64
    public let writeIndex: OpaquePointer
    public let readIndex: OpaquePointer
    public let overrunCount: OpaquePointer
    public let underrunCount: OpaquePointer
}

/// Allocates a ring. `capacityFrames` must be a power of two.
/// Call on the main thread only — this allocates.
public func makeRingBuffer(capacityFrames: Int, channels: Int) -> RingBuffer {
    precondition(capacityFrames > 0 && capacityFrames & (capacityFrames - 1) == 0,
                 "capacityFrames must be a power of two")
    let storage = UnsafeMutablePointer<Float>.allocate(capacity: capacityFrames * channels)
    storage.initialize(repeating: 0, count: capacityFrames * channels)
    return RingBuffer(
        storage: storage,
        capacityFrames: capacityFrames,
        channels: channels,
        mask: UInt64(capacityFrames - 1),
        writeIndex: rt_atomic_alloc(0),
        readIndex: rt_atomic_alloc(0),
        overrunCount: rt_atomic_alloc(0),
        underrunCount: rt_atomic_alloc(0)
    )
}

/// Main thread only.
public func destroyRingBuffer(_ ring: RingBuffer) {
    ring.storage.deinitialize(count: ring.capacityFrames * ring.channels)
    ring.storage.deallocate()
    rt_atomic_free(ring.writeIndex)
    rt_atomic_free(ring.readIndex)
    rt_atomic_free(ring.overrunCount)
    rt_atomic_free(ring.underrunCount)
}

/// Producer side. Real-time safe. Returns false and counts an overrun if the
/// block does not fit; a partial write is never performed, because half a
/// buffer of audio is worse than none.
@inline(__always)
@discardableResult
public func ringWrite(_ ring: RingBuffer,
                      _ source: UnsafePointer<Float>,
                      _ frames: Int) -> Bool {
    let write = rt_atomic_load_relaxed(ring.writeIndex)   // producer owns this
    let read = rt_atomic_load_acquire(ring.readIndex)
    let available = ring.capacityFrames - Int(write &- read)
    if frames > available {
        rt_atomic_add_relaxed(ring.overrunCount, 1)
        return false
    }

    let startFrame = Int(write & ring.mask)
    let firstChunk = min(frames, ring.capacityFrames - startFrame)
    let bytesPerFrame = ring.channels * MemoryLayout<Float>.size

    memcpy(ring.storage + startFrame * ring.channels, source, firstChunk * bytesPerFrame)
    if frames > firstChunk {
        memcpy(ring.storage,
               source + firstChunk * ring.channels,
               (frames - firstChunk) * bytesPerFrame)
    }

    rt_atomic_store_release(ring.writeIndex, write &+ UInt64(frames))
    return true
}

/// Consumer side. Real-time safe. On starvation the destination is filled with
/// silence and an underrun is counted — never stale audio.
@inline(__always)
public func ringRead(_ ring: RingBuffer,
                     _ destination: UnsafeMutablePointer<Float>,
                     _ frames: Int) {
    let read = rt_atomic_load_relaxed(ring.readIndex)     // consumer owns this
    let write = rt_atomic_load_acquire(ring.writeIndex)
    let filled = Int(write &- read)
    let bytesPerFrame = ring.channels * MemoryLayout<Float>.size

    if filled < frames {
        rt_atomic_add_relaxed(ring.underrunCount, 1)
        memset(destination, 0, frames * bytesPerFrame)
        return
    }

    let startFrame = Int(read & ring.mask)
    let firstChunk = min(frames, ring.capacityFrames - startFrame)

    memcpy(destination, ring.storage + startFrame * ring.channels, firstChunk * bytesPerFrame)
    if frames > firstChunk {
        memcpy(destination + firstChunk * ring.channels,
               ring.storage,
               (frames - firstChunk) * bytesPerFrame)
    }

    rt_atomic_store_release(ring.readIndex, read &+ UInt64(frames))
}

/// Observers. Safe from any thread. The result is a snapshot: when called
/// concurrently with the consumer it may over-estimate the fill level (the
/// consumer can drain frames between the two loads below), but it will never
/// under-estimate, and it will never underflow. Read `readIndex` before
/// `writeIndex` to guarantee that: `writeIndex` only ever grows, and the
/// `read` we already sampled is always <= the `write` we are about to sample,
/// so `write &- read` cannot wrap around to a huge unsigned value. Loading in
/// the opposite order can race with the consumer advancing `readIndex` past
/// an already-captured `write`, which underflows and traps when converted to
/// `Int`.
public func ringFillFrames(_ ring: RingBuffer) -> Int {
    let read = rt_atomic_load_acquire(ring.readIndex)
    let write = rt_atomic_load_acquire(ring.writeIndex)
    return Int(write &- read)
}

public func ringOverruns(_ ring: RingBuffer) -> UInt64 {
    rt_atomic_load_relaxed(ring.overrunCount)
}

public func ringUnderruns(_ ring: RingBuffer) -> UInt64 {
    rt_atomic_load_relaxed(ring.underrunCount)
}
