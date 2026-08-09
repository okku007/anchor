import CoreAudio
import Darwin
import RTPrimitives

/// Audio-thread state for microphone capture. POD only.
public struct CaptureState {
    /// Mono. Only channel 0 of the device is recorded — a second channel adds
    /// nothing to a correlation against a mono template.
    public let storage: UnsafeMutablePointer<Float>
    public let capacityFrames: Int
    public let writeIndex: OpaquePointer
    public let startHostTime: OpaquePointer
    public let capturing: OpaquePointer
}

let micCaptureProc: AudioDeviceIOProc = {
    _, _, inInputData, inInputTime, _, _, clientData in

    guard let clientData else { return noErr }
    rt_trap_mark_current_thread_realtime()
    let state = clientData.assumingMemoryBound(to: CaptureState.self)

    guard rt_atomic_load_acquire(state.pointee.capturing) != 0 else { return noErr }

    let list = inInputData.pointee
    guard list.mNumberBuffers == 1, let data = list.mBuffers.mData else { return noErr }

    let channels = Int(list.mBuffers.mNumberChannels)
    guard channels > 0 else {
        // Swift integer division by zero is a hard trap, not a NaN — a
        // buffer reporting 0 channels would otherwise kill the process from
        // this real-time thread (Task 7 review fix, I2). Nothing is played
        // from a capture path, so there is no analogous silencing concern
        // here (contrast clickSourceProc's I1 fix).
        return noErr
    }
    let frames = Int(list.mBuffers.mDataByteSize) / (channels * MemoryLayout<Float>.size)
    let source = data.assumingMemoryBound(to: Float.self)

    var index = Int(rt_atomic_load_relaxed(state.pointee.writeIndex))

    if index == 0 {
        let timestamp = inInputTime.pointee
        guard timestamp.mFlags.contains(.hostTimeValid) else { return noErr }
        rt_atomic_store_release(state.pointee.startHostTime, timestamp.mHostTime)
    }

    let count = min(frames, state.pointee.capacityFrames - index)
    // `while`, not `for frame in 0..<count`: Range<Int> iteration allocates
    // under an unoptimized (-Onone) build, and this proc runs on the
    // real-time thread. See silenceAllBuffers in PassthroughEngine.swift for
    // the same pattern and the measurement behind it.
    // `storage` is hoisted out of the loop (Task 7 review fix, M7): reaching
    // it via `state.pointee.storage` inside the loop re-reads the whole
    // 5-field struct on every iteration for no reason — these are the
    // hottest lines in the project.
    let storage = state.pointee.storage
    var frame = 0
    while frame < count {
        storage[index + frame] = source[frame * channels]
        frame += 1
    }
    index += count
    rt_atomic_store_release(state.pointee.writeIndex, UInt64(index))

    if index >= state.pointee.capacityFrames {
        rt_atomic_store_release(state.pointee.capturing, 0)
    }
    return noErr
}

/// Main thread only.
public final class MicCapture {

    private let device: AudioDeviceInfo
    private let statePointer: UnsafeMutablePointer<CaptureState>
    private var procID: AudioDeviceIOProcID?
    private var running = false
    public let sampleRate: Double
    public let capacityFrames: Int

    public init(device: AudioDeviceInfo,
                sampleRate: Double = 44100,
                capacitySeconds: Double = 1.5) throws {
        self.device = device
        self.sampleRate = sampleRate
        self.capacityFrames = Int(sampleRate * capacitySeconds)

        // The whole measurement chain assumes every device involved runs at
        // `sampleRate` — this project's global 44100 Hz constraint. Without
        // setting and confirming it here, a mic left running at whatever
        // rate it already happened to be at would silently corrupt every
        // downstream sample-offset-to-seconds conversion — an 8.8% error at
        // 48 kHz, larger than several of the effects this project exists to
        // distinguish, with no visible symptom. Mirrors PassthroughEngine
        // .init's identical pattern for its own two devices (Task 7 review
        // fix, I3).
        //
        // Read before writing (Task 7 review round 2, NEW-1, same rationale
        // as ClickSource.init): an unconditional write here would touch a
        // device-global property even when nothing needs to change, and if
        // this device is ever shared with another live IOProc, an
        // unconditional write risks forcing a HAL format change underneath
        // it. Skip the write when the device already reports the requested
        // rate; `waitForSampleRateConvergence` then confirms-and-returns on
        // its very first poll, at negligible cost.
        let currentRate = DeviceDiscovery.describe(
            id: device.id, scope: kAudioObjectPropertyScopeInput)?.nominalSampleRate ?? 0
        if currentRate != sampleRate {
            DeviceDiscovery.setNominalSampleRate(device.id, sampleRate)
        }
        let observedRate = waitForSampleRateConvergence(
            device.id, scope: kAudioObjectPropertyScopeInput, expected: sampleRate)
        guard observedRate == sampleRate else {
            throw EngineError.sampleRateDidNotConverge(
                device.name, requested: sampleRate, observed: observedRate)
        }

        statePointer = MicCapture.allocateState(capacityFrames: capacityFrames)
    }

    /// Test-only construction path that skips the sample-rate set/verify step
    /// above entirely — no CoreAudio call of any kind. `internal`, so it is
    /// invisible outside the `XM5Latency` module: in particular the
    /// `xm5-latency` executable target only ever sees `public` API, so this
    /// is unreachable from any real orchestration code and reachable only
    /// via `@testable import` (or another file inside this module, which
    /// must never use it either). Exists solely so hardware-free tests can
    /// exercise `beginCapture()`, `stop()`, the atomic accessors, and
    /// `withCapturedSamples` against a real instance without opening a
    /// device. Every real caller must go through the throwing public
    /// initializer above, which always verifies.
    internal init(unverifiedDevice device: AudioDeviceInfo,
                  sampleRate: Double = 44100,
                  capacitySeconds: Double = 1.5) {
        self.device = device
        self.sampleRate = sampleRate
        self.capacityFrames = Int(sampleRate * capacitySeconds)
        statePointer = MicCapture.allocateState(capacityFrames: capacityFrames)
    }

    private static func allocateState(capacityFrames: Int) -> UnsafeMutablePointer<CaptureState> {
        let storage = UnsafeMutablePointer<Float>.allocate(capacity: capacityFrames)
        storage.initialize(repeating: 0, count: capacityFrames)

        let state = CaptureState(
            storage: storage,
            capacityFrames: capacityFrames,
            writeIndex: rt_atomic_alloc(0),
            startHostTime: rt_atomic_alloc(0),
            capturing: rt_atomic_alloc(0)
        )
        let pointer = UnsafeMutablePointer<CaptureState>.allocate(capacity: 1)
        pointer.initialize(to: state)
        return pointer
    }

    deinit {
        stop()
        let state = statePointer.pointee
        state.storage.deinitialize(count: state.capacityFrames)
        state.storage.deallocate()
        rt_atomic_free(state.writeIndex)
        rt_atomic_free(state.startHostTime)
        rt_atomic_free(state.capturing)
        statePointer.deinitialize(count: 1)
        statePointer.deallocate()
    }

    public func start() throws {
        guard !running else { return }
        var status = AudioDeviceCreateIOProcID(device.id, micCaptureProc,
                                               UnsafeMutableRawPointer(statePointer), &procID)
        guard status == noErr else {
            stop()
            throw EngineError.coreAudio("AudioDeviceCreateIOProcID(mic)", status)
        }
        status = AudioDeviceStart(device.id, procID)
        guard status == noErr else {
            stop()
            throw EngineError.coreAudio("AudioDeviceStart(mic)", status)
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

    /// Discards any previous capture and starts recording from the next input
    /// buffer. Capture ends automatically when the buffer is full.
    public func beginCapture() {
        rt_atomic_store_release(statePointer.pointee.writeIndex, 0)
        rt_atomic_store_release(statePointer.pointee.startHostTime, 0)
        rt_atomic_store_release(statePointer.pointee.capturing, 1)
    }

    public var isCapturing: Bool {
        rt_atomic_load_acquire(statePointer.pointee.capturing) != 0
    }

    /// Host time of the first frame written during the most recent
    /// `beginCapture()`, or 0 if no frame has been captured yet since —
    /// the same "0 means nothing new" convention `ClickSource.emitHostTime`
    /// documents. A `beginCapture()` racing an in-flight IOProc can, in a
    /// narrow window, leave this at 0 while `capturedFrames` still advances
    /// (Task 7 review fix, M2, documentation only); treat 0 here as "no
    /// valid capture" when correlating.
    public var startHostTime: UInt64 {
        rt_atomic_load_acquire(statePointer.pointee.startHostTime)
    }

    public var capturedFrames: Int {
        Int(rt_atomic_load_acquire(statePointer.pointee.writeIndex))
    }

    /// Borrows the captured samples. Only call once capture has finished.
    public func withCapturedSamples<T>(_ body: (UnsafePointer<Float>, Int) -> T) -> T {
        body(UnsafePointer(statePointer.pointee.storage), capturedFrames)
    }
}
