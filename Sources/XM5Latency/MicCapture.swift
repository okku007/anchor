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
    var frame = 0
    while frame < count {
        state.pointee.storage[index + frame] = source[frame * channels]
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

        let storage = UnsafeMutablePointer<Float>.allocate(capacity: capacityFrames)
        storage.initialize(repeating: 0, count: capacityFrames)

        let state = CaptureState(
            storage: storage,
            capacityFrames: capacityFrames,
            writeIndex: rt_atomic_alloc(0),
            startHostTime: rt_atomic_alloc(0),
            capturing: rt_atomic_alloc(0)
        )
        statePointer = UnsafeMutablePointer<CaptureState>.allocate(capacity: 1)
        statePointer.initialize(to: state)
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
