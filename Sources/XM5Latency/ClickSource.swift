import CoreAudio
import Darwin
import RTPrimitives

/// Audio-thread state for the chirp emitter. POD only.
public struct ClickState {
    public let chirp: UnsafeMutablePointer<Float>
    public let chirpFrames: Int
    /// Read and written only by the audio thread, so a plain cell is correct.
    public let position: UnsafeMutablePointer<Int>
    public let armed: OpaquePointer
    public let emitHostTime: OpaquePointer
    public let firedCount: OpaquePointer
}

let clickSourceProc: AudioDeviceIOProc = {
    _, _, _, _, outOutputData, inOutputTime, clientData in

    guard let clientData else {
        // No state to consult, but the output buffer is still ours to fill —
        // never leave whatever stale bytes the HAL had in it playing into
        // BlackHole and on to the XM5. Same fix as passthroughOutputProc's
        // channel-mismatch path (Task 7 review fix, I1).
        silenceAllBuffers(outOutputData)
        return noErr
    }
    rt_trap_mark_current_thread_realtime()
    let state = clientData.assumingMemoryBound(to: ClickState.self)

    let list = outOutputData.pointee
    guard list.mNumberBuffers == 1, let data = list.mBuffers.mData else {
        // Also covers a deinterleaved (multi-buffer) device: the chirp is
        // never written for such a device either way, so silence rather than
        // emit stale bytes (Task 7 review fix, I1).
        silenceAllBuffers(outOutputData)
        return noErr
    }

    let channels = Int(list.mBuffers.mNumberChannels)
    guard channels > 0 else {
        // Swift integer division by zero is a hard trap, not a NaN — a
        // buffer reporting 0 channels would otherwise kill the process from
        // this real-time thread (Task 7 review fix, I2).
        silenceAllBuffers(outOutputData)
        return noErr
    }
    let byteCount = Int(list.mBuffers.mDataByteSize)
    let frames = byteCount / (channels * MemoryLayout<Float>.size)
    let destination = data.assumingMemoryBound(to: Float.self)
    memset(destination, 0, byteCount)

    var position = state.pointee.position.pointee

    if position == 0 {
        guard rt_atomic_load_acquire(state.pointee.armed) != 0 else { return noErr }
        // The chirp always begins at frame 0 of a buffer, so this buffer's
        // presentation time IS the emit time. Starting mid-buffer would work
        // too but would require offset arithmetic for no benefit.
        let timestamp = inOutputTime.pointee
        guard timestamp.mFlags.contains(.hostTimeValid) else { return noErr }
        rt_atomic_store_release(state.pointee.emitHostTime, timestamp.mHostTime)
        rt_atomic_store_release(state.pointee.armed, 0)
    }

    let count = min(frames, state.pointee.chirpFrames - position)
    // `while`, not `for frame in 0..<count` / `for channel in 0..<channels`:
    // Range<Int> iteration allocates under an unoptimized (-Onone) build, and
    // this proc runs on the real-time thread. See silenceAllBuffers in
    // PassthroughEngine.swift for the same pattern and the measurement behind it.
    // `chirp` is hoisted out of the loop (Task 7 review fix, M7): reaching it
    // via `state.pointee.chirp` inside the loop re-reads the whole 6-field
    // struct on every iteration for no reason — these are the hottest lines
    // in the project.
    let chirp = state.pointee.chirp
    var frame = 0
    while frame < count {
        let sample = chirp[position + frame]
        var channel = 0
        while channel < channels {
            destination[frame * channels + channel] = sample
            channel += 1
        }
        frame += 1
    }

    position += count
    if position >= state.pointee.chirpFrames {
        position = 0
        rt_atomic_add_relaxed(state.pointee.firedCount, 1)
    }
    state.pointee.position.pointee = position
    return noErr
}

/// Main thread only.
public final class ClickSource {

    private let device: AudioDeviceInfo
    private let statePointer: UnsafeMutablePointer<ClickState>
    private var procID: AudioDeviceIOProcID?
    private var running = false
    public let chirpFrames: Int

    public init(device: AudioDeviceInfo,
                sampleRate: Double = 44100,
                chirp: [Float]) throws {
        // An empty chirp makes chirpFrames == 0, so `position >= chirpFrames`
        // holds on every callback: firedCount would increment once per buffer
        // forever, and emitHostTime would be re-stamped every time armed is
        // set. Chirp.generate already guards the same class of degenerate
        // input (Task 7 review fix, M5).
        precondition(!chirp.isEmpty, "chirp must not be empty")
        self.device = device
        self.chirpFrames = chirp.count

        // The whole measurement chain assumes every device involved runs at
        // `sampleRate` — this project's global 44100 Hz constraint. Without
        // setting and confirming it here, an emitter left running at
        // whatever rate BlackHole already happened to be at would silently
        // corrupt every downstream sample-offset-to-seconds conversion.
        // Mirrors PassthroughEngine.init's identical pattern for its own two
        // devices (Task 7 review fix, I3).
        //
        // Read before writing (Task 7 review round 2, NEW-1): task-8-brief.md
        // constructs `ClickSource` against BlackHole AFTER `engine.start()`
        // has already made `PassthroughEngine`'s IOProc live on that same
        // device. Nominal sample rate is a device-global property, so an
        // unconditional write here would force the HAL to push a format
        // change through a running IOProc if the rate ever needed to move —
        // a glitch or an IO restart in the middle of a measurement. Skipping
        // the write when the device already reports the requested rate turns
        // this into a verifier that writes only when needed, which is what
        // "verify the rate" should have meant; `waitForSampleRateConvergence`
        // then confirms-and-returns on its very first poll, at negligible cost.
        let currentRate = DeviceDiscovery.describe(
            id: device.id, scope: kAudioObjectPropertyScopeOutput)?.nominalSampleRate ?? 0
        if currentRate != sampleRate {
            DeviceDiscovery.setNominalSampleRate(device.id, sampleRate)
        }
        let observedRate = waitForSampleRateConvergence(
            device.id, scope: kAudioObjectPropertyScopeOutput, expected: sampleRate)
        guard observedRate == sampleRate else {
            throw EngineError.sampleRateDidNotConverge(
                device.name, requested: sampleRate, observed: observedRate)
        }

        statePointer = ClickSource.allocateState(chirp: chirp)
    }

    /// Test-only construction path that skips the sample-rate set/verify step
    /// above entirely — no CoreAudio call of any kind. `internal`, so it is
    /// invisible outside the `XM5Latency` module: in particular the
    /// `xm5-latency` executable target only ever sees `public` API, so this
    /// is unreachable from any real orchestration code and reachable only
    /// via `@testable import` (or another file inside this module, which
    /// must never use it either). Exists solely so hardware-free tests can
    /// exercise `fire()`, `stop()`, and the atomic accessors against a real
    /// instance without opening a device. Every real caller must go through
    /// the throwing public initializer above, which always verifies.
    internal init(unverifiedDevice device: AudioDeviceInfo, chirp: [Float]) {
        precondition(!chirp.isEmpty, "chirp must not be empty")
        self.device = device
        self.chirpFrames = chirp.count
        statePointer = ClickSource.allocateState(chirp: chirp)
    }

    private static func allocateState(chirp: [Float]) -> UnsafeMutablePointer<ClickState> {
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: chirp.count)
        buffer.initialize(from: chirp, count: chirp.count)

        let position = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        position.initialize(to: 0)

        let state = ClickState(
            chirp: buffer,
            chirpFrames: chirp.count,
            position: position,
            armed: rt_atomic_alloc(0),
            emitHostTime: rt_atomic_alloc(0),
            firedCount: rt_atomic_alloc(0)
        )
        let pointer = UnsafeMutablePointer<ClickState>.allocate(capacity: 1)
        pointer.initialize(to: state)
        return pointer
    }

    deinit {
        stop()
        let state = statePointer.pointee
        state.chirp.deinitialize(count: state.chirpFrames)
        state.chirp.deallocate()
        state.position.deinitialize(count: 1)
        state.position.deallocate()
        rt_atomic_free(state.armed)
        rt_atomic_free(state.emitHostTime)
        rt_atomic_free(state.firedCount)
        statePointer.deinitialize(count: 1)
        statePointer.deallocate()
    }

    public func start() throws {
        guard !running else { return }
        var status = AudioDeviceCreateIOProcID(device.id, clickSourceProc,
                                               UnsafeMutableRawPointer(statePointer), &procID)
        guard status == noErr else {
            stop()
            throw EngineError.coreAudio("AudioDeviceCreateIOProcID(click)", status)
        }
        status = AudioDeviceStart(device.id, procID)
        guard status == noErr else {
            stop()
            throw EngineError.coreAudio("AudioDeviceStart(click)", status)
        }
        running = true
    }

    /// Stops and destroys whatever IOProc currently exists, regardless of
    /// `running`. Gated on `procID` being non-nil rather than on `running` so
    /// it is safe to call from `start()`'s failure paths (where the proc can
    /// be created — or even actively running — before `running` is ever set
    /// `true`) as well as from `deinit`. Idempotent: once `procID` is nil,
    /// repeat calls no-op. `AudioDeviceStop` is documented to block until the
    /// HAL guarantees the proc will not run again, which is what makes
    /// freeing `statePointer` in `deinit` right after this call sound.
    public func stop() {
        if let procID {
            AudioDeviceStop(device.id, procID)
            AudioDeviceDestroyIOProcID(device.id, procID)
            self.procID = nil
        }
        running = false
    }

    /// Requests one chirp at the next buffer boundary. Clears the previous
    /// emit timestamp so a stale value can never be mistaken for a fresh one.
    public func fire() {
        rt_atomic_store_release(statePointer.pointee.emitHostTime, 0)
        rt_atomic_store_release(statePointer.pointee.armed, 1)
    }

    /// Host time at which the most recent chirp began, or 0 if none has gone
    /// out since `fire()`.
    public var emitHostTime: UInt64 {
        rt_atomic_load_acquire(statePointer.pointee.emitHostTime)
    }

    public var firedCount: UInt64 {
        rt_atomic_load_acquire(statePointer.pointee.firedCount)
    }
}
