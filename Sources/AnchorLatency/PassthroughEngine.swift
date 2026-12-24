import CoreAudio
import Darwin
import Foundation
import RTPrimitives
import AnchorRender

/// State reachable from an audio thread.
///
/// Plain-old-data only — pointers and integers. `PassthroughEngine` below is a
/// class and is deliberately NOT referenced from any IOProc; the procs receive
/// a pointer to this struct instead. That is what guarantees no ARC traffic on
/// the audio thread.
public struct PassthroughState {
    public let ring: RingBuffer
    public let channels: Int
    public let procTicksTotal: OpaquePointer
    public let procTicksMax: OpaquePointer
    public let procCalls: OpaquePointer
    public let framesIn: OpaquePointer
    public let framesOut: OpaquePointer
    /// Non-nil turns the output IOProc into a binaural renderer. Nil is plain
    /// passthrough, which is what every Stage 0 command still wants.
    ///
    /// A raw pointer, not a reference: `PassthroughState` is POD and reachable
    /// from an IOProc, so it must stay free of anything ARC can act on. The
    /// owner of the `BinauralState` guarantees it outlives the engine.
    public let render: UnsafeMutablePointer<BinauralState>?

    public init(ring: RingBuffer,
                channels: Int,
                procTicksTotal: OpaquePointer,
                procTicksMax: OpaquePointer,
                procCalls: OpaquePointer,
                framesIn: OpaquePointer,
                framesOut: OpaquePointer,
                render: UnsafeMutablePointer<BinauralState>? = nil) {
        self.ring = ring
        self.channels = channels
        self.procTicksTotal = procTicksTotal
        self.procTicksMax = procTicksMax
        self.procCalls = procCalls
        self.framesIn = framesIn
        self.framesOut = framesOut
        self.render = render
    }
}

public enum EngineError: Error, CustomStringConvertible {
    case deviceNotFound(String)
    case hfpDetected(String, HFPStatus)
    case unsupportedChannelCount(String, Int)
    case coreAudio(String, OSStatus)
    /// `DeviceDiscovery.setNominalSampleRate` returning `true` only means the
    /// HAL accepted the request — CoreAudio applies sample-rate changes
    /// asynchronously. This fires when a bounded read-back poll after the
    /// request never observes the device actually running at the requested
    /// rate, which prevents starting IO silently at the wrong rate.
    case sampleRateDidNotConverge(String, requested: Double, observed: Double)

    public var description: String {
        switch self {
        case .deviceNotFound(let name):
            return "Device not found: \(name)"
        case .hfpDetected(let name, let status):
            return """
            \(name) is not in A2DP mode (\(status)).
            macOS has switched the link to HFP, which collapses audio to telephone
            bandwidth and would make any measurement meaningless. Make sure the
            input device is BlackHole 2ch and not the earbuds' microphone.
            See BUILD_SPEC §9.
            """
        case .unsupportedChannelCount(let name, let count):
            return "\(name) reports \(count) channels; this tool requires exactly 2."
        case .coreAudio(let what, let status):
            return "CoreAudio call failed: \(what) (OSStatus \(status))"
        case .sampleRateDidNotConverge(let name, let requested, let observed):
            return """
            \(name) did not converge to \(requested) Hz after the HAL accepted the \
            request (still reads \(observed) Hz). Sample-rate changes are \
            asynchronous; starting IO now would measure the wrong rate silently.
            """
        }
    }
}

public struct PassthroughStats {
    public let overruns: UInt64
    public let underruns: UInt64
    public let framesIn: UInt64
    public let framesOut: UInt64
    public let procCalls: UInt64
    public let meanProcSeconds: Double
    public let maxProcSeconds: Double
    public let ringFillFrames: Int
}

// MARK: - IOProcs (audio threads)

@inline(__always)
private func recordProcTime(_ state: UnsafeMutablePointer<PassthroughState>,
                            _ startTicks: UInt64) {
    let elapsed = mach_absolute_time() &- startTicks
    rt_atomic_add_relaxed(state.pointee.procTicksTotal, elapsed)
    rt_atomic_add_relaxed(state.pointee.procCalls, 1)
    // Monotonic max without a CAS loop: only ever grows, and a lost race
    // costs one sample of a diagnostic figure.
    if elapsed > rt_atomic_load_relaxed(state.pointee.procTicksMax) {
        rt_atomic_store_release(state.pointee.procTicksMax, elapsed)
    }
}

/// Reads BlackHole's input into the ring.
let passthroughInputProc: AudioDeviceIOProc = {
    _, _, inInputData, _, _, _, clientData in

    guard let clientData else { return noErr }
    rt_trap_mark_current_thread_realtime()
    let state = clientData.assumingMemoryBound(to: PassthroughState.self)
    let start = mach_absolute_time()

    let list = inInputData.pointee
    guard list.mNumberBuffers == 1,
          let data = list.mBuffers.mData,
          Int(list.mBuffers.mNumberChannels) == state.pointee.channels
    else { return noErr }

    let bytesPerFrame = state.pointee.channels * MemoryLayout<Float>.size
    let frames = Int(list.mBuffers.mDataByteSize) / bytesPerFrame

    ringWrite(state.pointee.ring, data.assumingMemoryBound(to: Float.self), frames)
    rt_atomic_add_relaxed(state.pointee.framesIn, UInt64(frames))
    recordProcTime(state, start)
    return noErr
}

/// Zero-fills every buffer CoreAudio handed us in an `AudioBufferList`,
/// including any beyond the first (e.g. a deinterleaved device presenting
/// more than one). `AudioBufferList.mBuffers` is the leading element of a C
/// flexible array whose true length is `mNumberBuffers`; walking it via a
/// pointer to that leading element (rather than a Swift collection wrapper)
/// keeps this real-time safe. No allocation, no ARC.
///
/// `internal` rather than `private` (Task 7 review fix, I1): originally
/// reachable only from `passthroughOutputProc`'s channel-mismatch path below,
/// it is now also called from `clickSourceProc` (`ClickSource.swift`) on its
/// own early-return paths, for the identical reason — an unwritten output
/// buffer plays whatever stale bytes the HAL already had into someone's ears.
@inline(__always)
func silenceAllBuffers(_ list: UnsafeMutablePointer<AudioBufferList>) {
    let count = Int(list.pointee.mNumberBuffers)
    withUnsafeMutablePointer(to: &list.pointee.mBuffers) { firstBuffer in
        // `while`, not `for i in 0..<count`: Range<Int> iteration allocates
        // under -Onone, and this function runs on the real-time thread.
        var i = 0
        while i < count {
            let buffer = firstBuffer[i]
            if let data = buffer.mData {
                memset(data, 0, Int(buffer.mDataByteSize))
            }
            i += 1
        }
    }
}

/// Drains the ring to the XM5.
let passthroughOutputProc: AudioDeviceIOProc = {
    _, _, _, _, outOutputData, _, clientData in

    guard let clientData else { return noErr }
    rt_trap_mark_current_thread_realtime()
    let state = clientData.assumingMemoryBound(to: PassthroughState.self)
    let start = mach_absolute_time()

    let list = outOutputData.pointee
    guard list.mNumberBuffers == 1, let data = list.mBuffers.mData else {
        // Never emit garbage into someone's ears on a channel-layout
        // surprise — silence whatever buffer(s) CoreAudio actually gave us
        // even though we can't route ring audio into an unexpected layout.
        silenceAllBuffers(outOutputData)
        return noErr
    }

    let channels = Int(list.mBuffers.mNumberChannels)
    let destination = data.assumingMemoryBound(to: Float.self)

    if channels == state.pointee.channels {
        let frames = Int(list.mBuffers.mDataByteSize) / (channels * MemoryLayout<Float>.size)
        // The `channels == 2` guard is not redundant with the outer check: the
        // renderer's de-interleave and interleave steps hardcode a stride of 2,
        // so a device that somehow presents a matching non-stereo layout must
        // fall back to passthrough rather than write past the end of a buffer.
        if channels == 2, let render = state.pointee.render {
            // Drain the ring into the renderer's own scratch, then render into
            // the hardware buffer. Two steps rather than in-place because the
            // FIR needs the whole input block before it can produce any output
            // sample.
            let scratch = binauralInputScratch(render)
            ringRead(state.pointee.ring, scratch, frames)
            renderBinaural(render, scratch, destination, frames)
        } else {
            ringRead(state.pointee.ring, destination, frames)
        }
        rt_atomic_add_relaxed(state.pointee.framesOut, UInt64(frames))
    } else {
        // Never emit garbage into someone's ears on a channel-layout surprise.
        memset(destination, 0, Int(list.mBuffers.mDataByteSize))
    }

    recordProcTime(state, start)
    return noErr
}

// MARK: - Setup helpers (main thread only)

/// Polls until `id` reports `nominalSampleRate == expected`, or gives up.
///
/// `DeviceDiscovery.setNominalSampleRate` returning `true` only means the HAL
/// *accepted* the request — CoreAudio applies sample-rate changes
/// asynchronously. Starting IO immediately after the request can silently
/// start at the old rate with no visible symptom, so `PassthroughEngine.init`
/// calls this and fails loudly instead of guessing. Main-thread-only setup
/// code; never reachable from an IOProc.
///
/// `internal` rather than `private` (Task 7 review fix, I3): also used by
/// `ClickSource.init`/`MicCapture.init`, which previously had no equivalent
/// check at all — a mic or emitter left running at whatever rate it already
/// happened to be at would silently corrupt every downstream sample-offset-
/// to-seconds conversion (see `HostTime.ticksPerFrame`).
func waitForSampleRateConvergence(_ id: AudioObjectID,
                                  scope: AudioObjectPropertyScope,
                                  expected: Double,
                                  attempts: Int = 20,
                                  pollInterval: TimeInterval = 0.05) -> Double {
    var observed: Double = 0
    for _ in 0..<attempts {
        observed = DeviceDiscovery.describe(id: id, scope: scope)?.nominalSampleRate ?? 0
        if observed == expected { return observed }
        Thread.sleep(forTimeInterval: pollInterval)
    }
    return observed
}

// MARK: - Engine (main thread only)

public final class PassthroughEngine {

    private let input: AudioDeviceInfo
    private let outputLock = NSLock()
    private var outputStorage: AudioDeviceInfo
    /// The output device the IOProc is currently bound to.
    ///
    /// Lock-guarded, and a `var`, because a Bluetooth reconnect replaces the
    /// device's `AudioObjectID`: the HAL's device-list listener reads this on
    /// `deviceWatchQueue` while the control thread rewrites it in
    /// `reacquireOutput()`. Never reachable from an IOProc — the audio threads
    /// see `statePointer` and nothing else.
    private var output: AudioDeviceInfo {
        get { outputLock.withLock { outputStorage } }
        set { outputLock.withLock { outputStorage = newValue } }
    }
    /// The device IDs the render loop should check for liveness. Reading
    /// `output.id` directly from outside would capture an ID that a reconnect
    /// can invalidate at any moment.
    public var outputDeviceID: AudioObjectID { output.id }
    /// The input device, for callers that need to read a property off BlackHole —
    /// its volume lives on the output scope of this same object.
    public var inputDeviceID: AudioObjectID { input.id }
    public var outputDeviceName: String { output.name }

    private let sampleRate: Double
    private let bufferFrames: UInt32
    private let statePointer: UnsafeMutablePointer<PassthroughState>
    private var inputProcID: AudioDeviceIOProcID?
    private var outputProcID: AudioDeviceIOProcID?
    private var running = false
    /// False while the output device is missing and IO is torn down. The render
    /// loop retries `reacquireOutput()` on this.
    public var isRunning: Bool { running }
    /// Set once by `installSafetyTrap()`. The real-time safety trap is a
    /// single process-wide global (one `malloc_logger`), so `stop()` and
    /// `start()` below consult this rather than touching it unconditionally
    /// — an engine that never armed the trap must never disarm a different
    /// engine's, and an engine that did arm it must re-arm on every `start()`
    /// rather than leave it disarmed (and its counter reading stale) after
    /// the first `stop()`.
    private var trapArmed = false

    /// The violation count when IO last went up or came down.
    ///
    /// Violations accrued between a `stop()` and the `start()` that follows it belong
    /// to CoreAudio tearing down a dead device's IOProc thread, not to the render
    /// core. Snapshotting at BOTH edges keeps the measured window to "IO was
    /// continuously running", which is the only window Stage 0 §2.3 is about. See
    /// `rtReport`.
    private var violationsAtWindowStart: UInt32 = 0
    /// How many times the output device was rebuilt onto a new ID. Reported so a
    /// non-zero total has a visible explanation.
    public private(set) var outputRestarts = 0

    /// Violations accrued since IO last came up, i.e. excluding teardown windows.
    public var violationsWhileRendering: UInt32 {
        let now = rt_trap_violation_count()
        return now >= violationsAtWindowStart ? now - violationsAtWindowStart : 0
    }

    /// Called on `deviceWatchQueue` whenever the HAL's device list stops agreeing
    /// with the output device this engine holds — either it vanished or it came
    /// back under a new ID. `.present` is never reported; it is the quiet case.
    ///
    /// It carries the change rather than only announcing loss because the loss and
    /// the return are the same event seen twice, and only the return can restore
    /// audio. The callback must not rebind anything itself: IO lifecycle belongs to
    /// the control thread, which is the only thread that also owns the bypass state
    /// and the terminal.
    ///
    /// `@Sendable` and not on the main queue on purpose: `render`'s loop owns the
    /// main thread in a `usleep` cycle and never returns to the run loop, so a block
    /// dispatched to `DispatchQueue.main` would sit in the queue forever and the
    /// recovery would never fire.
    public var onOutputDeviceChanged: (@Sendable (OutputDeviceChange) -> Void)?

    private let deviceWatchQueue = DispatchQueue(label: "anchor.device-watch")
    private var deviceListListener: AudioObjectPropertyListenerBlock?

    public init(input: AudioDeviceInfo,
                output: AudioDeviceInfo,
                bufferFrames: UInt32,
                sampleRate: Double = 44100,
                ringCapacityFrames: Int = 16384,
                render: UnsafeMutablePointer<BinauralState>? = nil) throws {
        guard input.inputChannels == 2 else {
            throw EngineError.unsupportedChannelCount(input.name, input.inputChannels)
        }
        guard output.outputChannels == 2 else {
            throw EngineError.unsupportedChannelCount(output.name, output.outputChannels)
        }
        let hfpStatus = checkHFP(output)
        guard hfpStatus == .ok else {
            throw EngineError.hfpDetected(output.name, hfpStatus)
        }

        self.input = input
        self.outputStorage = output
        self.sampleRate = sampleRate
        self.bufferFrames = bufferFrames

        try PassthroughEngine.configure(input, scope: kAudioObjectPropertyScopeInput,
                                        sampleRate: sampleRate, bufferFrames: bufferFrames)
        try PassthroughEngine.configure(output, scope: kAudioObjectPropertyScopeOutput,
                                        sampleRate: sampleRate, bufferFrames: bufferFrames)

        let state = PassthroughState(
            ring: makeRingBuffer(capacityFrames: ringCapacityFrames, channels: 2),
            channels: 2,
            procTicksTotal: rt_atomic_alloc(0),
            procTicksMax: rt_atomic_alloc(0),
            procCalls: rt_atomic_alloc(0),
            framesIn: rt_atomic_alloc(0),
            framesOut: rt_atomic_alloc(0),
            render: render
        )
        statePointer = UnsafeMutablePointer<PassthroughState>.allocate(capacity: 1)
        statePointer.initialize(to: state)
    }

    /// Puts one device into the rate and buffer size this engine runs at.
    ///
    /// Split out of `init` because a reconnected output device arrives with
    /// whatever rate and buffer size the HAL last gave it, and needs exactly the
    /// same treatment before IO can start on it again — see `reacquireOutput()`.
    /// Static so `init` can call it before the instance is fully formed.
    private static func configure(_ device: AudioDeviceInfo,
                                  scope: AudioObjectPropertyScope,
                                  sampleRate: Double,
                                  bufferFrames: UInt32) throws {
        DeviceDiscovery.setNominalSampleRate(device.id, sampleRate)

        // Sample-rate changes are asynchronous — read back and confirm the
        // rate actually took before doing anything else, rather than trusting
        // the HAL's "accepted" response. See EngineError.sampleRateDidNotConverge.
        let observed = waitForSampleRateConvergence(device.id, scope: scope,
                                                    expected: sampleRate)
        guard observed == sampleRate else {
            throw EngineError.sampleRateDidNotConverge(
                device.name, requested: sampleRate, observed: observed)
        }

        DeviceDiscovery.setBufferFrameSize(device.id, bufferFrames)
    }

    /// Re-resolves the output device by UID and rebinds IO onto it.
    ///
    /// This is the whole recovery from a Bluetooth disconnect. The IOProcs are
    /// bound to an `AudioObjectID`, the reconnect mints a new one, and nothing in
    /// CoreAudio reports an error when a proc's device stops existing — it simply
    /// never calls the proc again. Only re-resolving by UID and creating fresh
    /// procs brings audio back, which is why dropping to bypass on loss was never
    /// a recovery: it changed what the output proc computed while the proc itself
    /// was already dead.
    ///
    /// Returns false when the device is still absent, so the caller can keep
    /// retrying without treating "not back yet" as an error. Throws only when the
    /// device IS back but is unusable — HFP, wrong channel count, a rate that will
    /// not converge — because those are conditions the user has to be told about
    /// and can act on.
    ///
    /// Control thread only: it takes IO down and puts it back up, and `stop()`
    /// and `start()` have no synchronisation of their own.
    @discardableResult
    public func reacquireOutput() throws -> Bool {
        let current = output
        switch outputDeviceChange(currentID: current.id, uid: current.uid,
                                  in: DeviceDiscovery.all()) {
        case .gone:
            return false

        case .present:
            // Still under the ID we hold. Either nothing happened, or it left and
            // returned between two polls; in the latter case the procs are dead
            // even though the ID matches, so restart if IO is down.
            if !running {
                try PassthroughEngine.configure(current, scope: kAudioObjectPropertyScopeOutput,
                                                sampleRate: sampleRate, bufferFrames: bufferFrames)
                try start()
            }
            return true

        case .movedTo(let newID):
            guard let described = DeviceDiscovery.describe(
                id: newID, scope: kAudioObjectPropertyScopeOutput) else { return false }
            guard described.outputChannels == 2 else {
                throw EngineError.unsupportedChannelCount(described.name,
                                                          described.outputChannels)
            }
            // Buds very often come back on HFP rather than A2DP. Starting IO
            // anyway would hand back audio that sounds like a phone call and
            // silently invalidate every measurement after it.
            let hfpStatus = checkHFP(described)
            guard hfpStatus == .ok else {
                throw EngineError.hfpDetected(described.name, hfpStatus)
            }

            stop()
            try PassthroughEngine.configure(described, scope: kAudioObjectPropertyScopeOutput,
                                            sampleRate: sampleRate, bufferFrames: bufferFrames)
            output = described
            try start()
            outputRestarts += 1
            return true
        }
    }

    /// Registers for HAL device-list changes so a disappearing output device is
    /// noticed rather than assumed away (BUILD_SPEC §5.5 item 4), and so its
    /// return under a new ID is noticed too.
    ///
    /// Main thread only. The block runs on `deviceWatchQueue`, never on an IOProc.
    public func watchForDeviceLoss() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)

        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            // Read through `output` rather than capturing the ID once: the whole
            // point is that the ID changes underneath this listener.
            let current = self.output
            let change = outputDeviceChange(currentID: current.id, uid: current.uid,
                                            in: DeviceDiscovery.all())
            guard change != .present else { return }
            self.onOutputDeviceChanged?(change)
        }
        deviceListListener = listener
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
                                            &address, deviceWatchQueue, listener)
    }

    private func stopWatchingForDeviceLoss() {
        guard let listener = deviceListListener else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
                                               &address, deviceWatchQueue, listener)
        deviceListListener = nil
    }

    deinit {
        stopWatchingForDeviceLoss()
        stop()
        destroyRingBuffer(statePointer.pointee.ring)
        rt_atomic_free(statePointer.pointee.procTicksTotal)
        rt_atomic_free(statePointer.pointee.procTicksMax)
        rt_atomic_free(statePointer.pointee.procCalls)
        rt_atomic_free(statePointer.pointee.framesIn)
        rt_atomic_free(statePointer.pointee.framesOut)
        statePointer.deinitialize(count: 1)
        statePointer.deallocate()
    }

    /// Arms the real-time safety trap for the lifetime of this engine: marks
    /// this engine as the trap's owner (see `trapArmed`), resets the counter
    /// and thread table, and installs the hook. Call before `start()`. Every
    /// subsequent `start()` re-installs (idempotent) and every `stop()`
    /// uninstalls, so a start/stop/start cycle keeps measuring rather than
    /// silently freezing at the first run's count. Main thread only.
    public func installSafetyTrap() {
        trapArmed = true
        rt_trap_reset()
        rt_trap_install()
    }

    public var safetyViolations: UInt32 {
        rt_trap_violation_count()
    }

    /// True if the real-time thread table overflowed while this trap was
    /// armed — see `rt_trap_overflowed()`. When true, `safetyViolations` may
    /// be an undercount and must not be reported as a clean pass.
    public var safetyTrapOverflowed: Bool {
        rt_trap_overflowed()
    }

    public func start() throws {
        guard !running else { return }
        if trapArmed { rt_trap_install() }
        let context = UnsafeMutableRawPointer(statePointer)

        var status = AudioDeviceCreateIOProcID(input.id, passthroughInputProc,
                                               context, &inputProcID)
        guard status == noErr else {
            stop()
            throw EngineError.coreAudio("AudioDeviceCreateIOProcID(input)", status)
        }
        status = AudioDeviceCreateIOProcID(output.id, passthroughOutputProc,
                                           context, &outputProcID)
        guard status == noErr else {
            stop()
            throw EngineError.coreAudio("AudioDeviceCreateIOProcID(output)", status)
        }

        // Start the consumer first so the ring is being drained before it
        // begins to fill; the reverse order would burn latency as standing
        // fill level.
        status = AudioDeviceStart(output.id, outputProcID)
        guard status == noErr else {
            stop()
            throw EngineError.coreAudio("AudioDeviceStart(output)", status)
        }
        status = AudioDeviceStart(input.id, inputProcID)
        guard status == noErr else {
            // Output is already live at this point — stop() below must (and
            // does) unwind it, not just the not-yet-started input side.
            stop()
            throw EngineError.coreAudio("AudioDeviceStart(input)", status)
        }
        running = true
        // IO is up: the rendering window starts here, after every allocation the
        // restart itself caused.
        violationsAtWindowStart = rt_trap_violation_count()
    }

    /// Stops and destroys whatever IOProcs currently exist, regardless of
    /// `running`. Gated on `inputProcID`/`outputProcID` being non-nil rather
    /// than on `running` so it is safe to call from `start()`'s failure paths
    /// (where a proc can be created or even actively running before `running`
    /// is ever set `true`) as well as from `deinit`. Idempotent: once both IDs
    /// are nil, repeat calls no-op.
    public func stop() {
        // Before anything is torn down: everything after this point is teardown, and
        // must not be attributed to rendering.
        violationsAtWindowStart = rt_trap_violation_count()
        if trapArmed { rt_trap_uninstall() }
        if let inputProcID {
            AudioDeviceStop(input.id, inputProcID)
            AudioDeviceDestroyIOProcID(input.id, inputProcID)
            self.inputProcID = nil
        }
        if let outputProcID {
            AudioDeviceStop(output.id, outputProcID)
            AudioDeviceDestroyIOProcID(output.id, outputProcID)
            self.outputProcID = nil
        }
        running = false
    }

    public var stats: PassthroughStats {
        let state = statePointer.pointee
        let calls = rt_atomic_load_relaxed(state.procCalls)
        let totalTicks = rt_atomic_load_relaxed(state.procTicksTotal)
        let maxTicks = rt_atomic_load_relaxed(state.procTicksMax)
        return PassthroughStats(
            overruns: ringOverruns(state.ring),
            underruns: ringUnderruns(state.ring),
            framesIn: rt_atomic_load_relaxed(state.framesIn),
            framesOut: rt_atomic_load_relaxed(state.framesOut),
            procCalls: calls,
            meanProcSeconds: calls > 0
                ? HostTime.seconds(fromTicks: totalTicks) / Double(calls) : 0,
            maxProcSeconds: HostTime.seconds(fromTicks: maxTicks),
            ringFillFrames: ringFillFrames(state.ring)
        )
    }
}
