import CoreAudio
import Darwin
import RTPrimitives
import XCTest
@testable import AnchorLatency

/// Hardware-free coverage for `MicCapture`. Nothing in this file registers
/// an IOProc against a real device, calls `AudioDeviceStart`, or opens an
/// audio stream — `start()` is never called anywhere below, and the one test
/// that calls the public, throwing `init(device:sampleRate:capacitySeconds:)`
/// does so specifically to prove it *fails* against an unreachable device,
/// never to get a working instance from it.
///
/// Same two-layer approach as `ClickSourceTests.swift`:
///
/// - **Class-level**: construction/teardown, `capacityFrames` arithmetic, the
///   atomic-backed accessors' initial values, `beginCapture()`'s effect on
///   those accessors, and `withCapturedSamples`'s borrowing contract in the
///   only state reachable without hardware (an instance that has never
///   captured any real samples).
/// - **Proc-level**: `micCaptureProc` and `CaptureState` are `internal`, so
///   the real production IOProc closure is called directly against a
///   hand-built `CaptureState` and synthetic `AudioBufferList`/
///   `AudioTimeStamp` values — no device required.
///
/// **Task 7 review fix, I3:** the public initializer now sets and verifies
/// the device's sample rate before doing anything else (matching
/// `PassthroughEngine.init`), which means it can no longer succeed against a
/// fake device ID — there is no such thing as a hardware-free *successful*
/// call to it any more (`PassthroughEngine.init` has had this same property,
/// untested for exactly this reason, since it was written). The class-level
/// tests below that need a *working* instance construct one via
/// `MicCapture(unverifiedDevice:sampleRate:capacitySeconds:)` instead — an
/// `internal`, non-throwing initializer that skips the CoreAudio rate check
/// entirely. It is invisible outside this module (the `anchor`
/// executable target only ever sees `public` API), reachable only from
/// `@testable import` or another file inside `AnchorLatency` itself, and
/// documented at its declaration as test-only.
/// `testInitThrowsSampleRateDidNotConvergeForUnreachableDevice` below is
/// what proves the *public* initializer's new rate-check fires.
///
/// One thing this file deliberately does NOT claim to cover: that
/// `MicCapture.withCapturedSamples`, called on a live class instance,
/// exposes genuinely non-zero recorded audio. `MicCapture.statePointer` is
/// `private`, and the only thing that ever advances `writeIndex`/writes into
/// `storage` is `micCaptureProc` running against that exact private pointer
/// — which only happens once a real IOProc is registered and driven by
/// CoreAudio. There is no hardware-free way to get non-zero data into a
/// live `MicCapture`'s own storage. What IS covered here, and is the
/// strongest available proxy: `micCaptureProc` is proven (below) to write
/// the correct channel-0 samples into whatever `CaptureState.storage` it is
/// given — the exact same storage `withCapturedSamples` reads back — and
/// `withCapturedSamples`'s pointer/count-forwarding contract is proven
/// separately against a live instance in its only reachable (empty) state.
final class MicCaptureTests: XCTestCase {

    // MARK: - Fixtures

    private func fakeDevice(id: AudioObjectID = 9_999_998) -> AudioDeviceInfo {
        AudioDeviceInfo(
            id: id, uid: "fake-mic-uid", name: "Fake Input",
            inputChannels: 1, outputChannels: 0,
            nominalSampleRate: 44100, availableSampleRates: [44100],
            latencyFrames: 0, safetyOffsetFrames: 0,
            streamLatencyFrames: 0, bufferFrameSize: 0
        )
    }

    // MARK: - Proc-level fixtures (bypass the class; CaptureState fields are internal)

    private func makeCaptureState(capacityFrames: Int) -> UnsafeMutablePointer<CaptureState> {
        let storage = UnsafeMutablePointer<Float>.allocate(capacity: capacityFrames)
        storage.initialize(repeating: 0, count: capacityFrames)
        let state = CaptureState(
            storage: storage, capacityFrames: capacityFrames,
            writeIndex: rt_atomic_alloc(0), startHostTime: rt_atomic_alloc(0),
            capturing: rt_atomic_alloc(0))
        let pointer = UnsafeMutablePointer<CaptureState>.allocate(capacity: 1)
        pointer.initialize(to: state)
        return pointer
    }

    private func freeCaptureState(_ pointer: UnsafeMutablePointer<CaptureState>) {
        let state = pointer.pointee
        state.storage.deinitialize(count: state.capacityFrames)
        state.storage.deallocate()
        rt_atomic_free(state.writeIndex)
        rt_atomic_free(state.startHostTime)
        rt_atomic_free(state.capturing)
        pointer.deinitialize(count: 1)
        pointer.deallocate()
    }

    /// A genuine single-buffer, interleaved `AudioBufferList` whose samples
    /// are laid out `[frame0ch0, frame0ch1, ..., frame1ch0, frame1ch1, ...]`,
    /// matching what CoreAudio hands `micCaptureProc`.
    private func makeInputList(channels: Int,
                               samples: [Float]) -> UnsafeMutablePointer<AudioBufferList> {
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<AudioBufferList>.stride,
            alignment: MemoryLayout<AudioBufferList>.alignment)
        let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        list.pointee.mNumberBuffers = 1
        let data = UnsafeMutablePointer<Float>.allocate(capacity: samples.count)
        data.initialize(from: samples, count: samples.count)
        list.pointee.mBuffers = AudioBuffer(
            mNumberChannels: UInt32(channels),
            mDataByteSize: UInt32(samples.count * MemoryLayout<Float>.size),
            mData: UnsafeMutableRawPointer(data))
        return list
    }

    private func freeInputList(_ list: UnsafeMutablePointer<AudioBufferList>) {
        let buffer = list.pointee.mBuffers
        if let data = buffer.mData {
            let typed = data.assumingMemoryBound(to: Float.self)
            typed.deinitialize(count: Int(buffer.mDataByteSize) / MemoryLayout<Float>.size)
            typed.deallocate()
        }
        UnsafeMutableRawPointer(list).deallocate()
    }

    /// A zeroed, unused `AudioBufferList` for the parameter `micCaptureProc`
    /// never dereferences (`outOutputData`), which nonetheless must be a
    /// valid pointer because the C signature is non-optional. Also doubles
    /// as an `mNumberBuffers == 0` input fixture (M3): it is zero-initialized,
    /// so `mNumberBuffers` reads 0.
    private func makeUnusedBufferList() -> UnsafeMutablePointer<AudioBufferList> {
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<AudioBufferList>.stride,
            alignment: MemoryLayout<AudioBufferList>.alignment)
        raw.initializeMemory(as: UInt8.self, repeating: 0,
                             count: MemoryLayout<AudioBufferList>.stride)
        return raw.bindMemory(to: AudioBufferList.self, capacity: 1)
    }

    private func freeUnusedBufferList(_ list: UnsafeMutablePointer<AudioBufferList>) {
        UnsafeMutableRawPointer(list).deallocate()
    }

    /// A genuine two-buffer `AudioBufferList`, matching what a deinterleaved
    /// input device presents. `mBuffers` is the leading element of a C
    /// flexible array whose true length is `mNumberBuffers`, so this needs
    /// storage sized for two `AudioBuffer`s, not just
    /// `sizeof(AudioBufferList)`.
    private func makeTwoBufferInputList(frames: Int, fill: Float) -> UnsafeMutablePointer<AudioBufferList> {
        let byteSize = MemoryLayout<AudioBufferList>.stride + MemoryLayout<AudioBuffer>.stride
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: byteSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        list.pointee.mNumberBuffers = 2
        withUnsafeMutablePointer(to: &list.pointee.mBuffers) { firstBuffer in
            for i in 0..<2 {
                let data = UnsafeMutablePointer<Float>.allocate(capacity: frames)
                data.initialize(repeating: fill, count: frames)
                firstBuffer[i] = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(frames * MemoryLayout<Float>.size),
                    mData: UnsafeMutableRawPointer(data))
            }
        }
        return list
    }

    private func freeTwoBufferInputList(_ list: UnsafeMutablePointer<AudioBufferList>) {
        withUnsafeMutablePointer(to: &list.pointee.mBuffers) { firstBuffer in
            for i in 0..<2 {
                if let data = firstBuffer[i].mData {
                    let typed = data.assumingMemoryBound(to: Float.self)
                    typed.deinitialize(count: Int(firstBuffer[i].mDataByteSize) / MemoryLayout<Float>.size)
                    typed.deallocate()
                }
            }
        }
        UnsafeMutableRawPointer(list).deallocate()
    }

    /// A single-buffer `AudioBufferList` whose `mData` is `nil` — CoreAudio
    /// is documented to allow this for a buffer that is temporarily
    /// unavailable.
    private func makeInputListWithNilData(channels: Int,
                                          frames: Int) -> UnsafeMutablePointer<AudioBufferList> {
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<AudioBufferList>.stride,
            alignment: MemoryLayout<AudioBufferList>.alignment)
        let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        list.pointee.mNumberBuffers = 1
        list.pointee.mBuffers = AudioBuffer(
            mNumberChannels: UInt32(channels),
            mDataByteSize: UInt32(frames * channels * MemoryLayout<Float>.size),
            mData: nil)
        return list
    }

    private func freeInputListStructOnly(_ list: UnsafeMutablePointer<AudioBufferList>) {
        UnsafeMutableRawPointer(list).deallocate()
    }

    private func makeTimeStamp(hostTime: UInt64,
                               valid: Bool) -> UnsafeMutablePointer<AudioTimeStamp> {
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<AudioTimeStamp>.stride,
            alignment: MemoryLayout<AudioTimeStamp>.alignment)
        raw.initializeMemory(as: UInt8.self, repeating: 0,
                             count: MemoryLayout<AudioTimeStamp>.stride)
        let pointer = raw.bindMemory(to: AudioTimeStamp.self, capacity: 1)
        pointer.pointee.mHostTime = hostTime
        pointer.pointee.mFlags = valid ? .hostTimeValid : []
        return pointer
    }

    private func freeTimeStamp(_ pointer: UnsafeMutablePointer<AudioTimeStamp>) {
        UnsafeMutableRawPointer(pointer).deallocate()
    }

    private func storageContents(_ state: UnsafeMutablePointer<CaptureState>) -> [Float] {
        Array(UnsafeBufferPointer(start: state.pointee.storage, count: state.pointee.capacityFrames))
    }

    // MARK: - Construction / teardown (via the test-only, unverified initializer)

    func testUnverifiedInitSetsCapacityFrames() {
        let mic = MicCapture(unverifiedDevice: fakeDevice(), sampleRate: 44100, capacitySeconds: 1.5)
        XCTAssertEqual(mic.capacityFrames, 66150)
    }

    func testUnverifiedInitStoresSampleRate() {
        let mic = MicCapture(unverifiedDevice: fakeDevice(), sampleRate: 48000, capacitySeconds: 1.0)
        XCTAssertEqual(mic.sampleRate, 48000)
    }

    func testUnverifiedInitAcceptsDefaults() {
        // sampleRate defaults to 44100, capacitySeconds to 1.5, per the
        // brief's exact signature: 44100 * 1.5 = 66150.
        let mic = MicCapture(unverifiedDevice: fakeDevice())
        XCTAssertEqual(mic.capacityFrames, 66150)
    }

    func testDeinitWithoutStartDoesNotCrash() {
        var mic: MicCapture? = MicCapture(unverifiedDevice: fakeDevice())
        mic = nil
        XCTAssertNil(mic)
    }

    func testStopBeforeStartIsANoOp() {
        let mic = MicCapture(unverifiedDevice: fakeDevice())
        // procID is nil the whole time here, so this never calls into
        // CoreAudio at all (see the `if let procID` gate in MicCapture.stop()).
        mic.stop()
        mic.stop()
        XCTAssertFalse(mic.isCapturing)
    }

    // MARK: - I3: the public initializer's new sample-rate verification

    /// Proves the fix for I3 (Task 7 review): the public initializer now
    /// sets and verifies the device's nominal sample rate before doing
    /// anything else, exactly like `PassthroughEngine.init`. A device ID
    /// that cannot be described by the HAL can never converge, so this must
    /// throw `sampleRateDidNotConverge` rather than silently succeed with an
    /// unverified rate — the failure mode that would otherwise inflate every
    /// downstream latency figure by however far the mic's real rate differs
    /// from 44100 Hz, silently. Runs the real polling loop
    /// (`waitForSampleRateConvergence`'s default 20 attempts x 50ms), so this
    /// test takes about a second — that cost is inherent to testing the real
    /// convergence-failure path hardware-free, not a bug in the test.
    func testInitThrowsSampleRateDidNotConvergeForUnreachableDevice() {
        let device = fakeDevice()
        XCTAssertThrowsError(try MicCapture(device: device)) { error in
            guard case let EngineError.sampleRateDidNotConverge(name, requested, observed) = error else {
                XCTFail("expected sampleRateDidNotConverge, got \(error)")
                return
            }
            XCTAssertEqual(name, device.name)
            XCTAssertEqual(requested, 44100)
            XCTAssertEqual(observed, 0,
                           "an undescribable device ID reads back as 0 Hz on every poll")
        }
    }

    // MARK: - capacityFrames arithmetic

    func testCapacityFramesTruncatesToWholeFrames() {
        // 44100 * (1.0 / 100) = 441.0 exactly, but pick a case that does not
        // land on an integer to confirm truncation, not rounding.
        let mic = MicCapture(unverifiedDevice: fakeDevice(), sampleRate: 44100, capacitySeconds: 0.00003)
        XCTAssertEqual(mic.capacityFrames, Int(44100 * 0.00003))
        XCTAssertEqual(mic.capacityFrames, 1)  // 1.323 truncates to 1
    }

    func testCapacityFramesForVariousSampleRatesAndDurations() {
        let cases: [(rate: Double, seconds: Double, expected: Int)] = [
            (44100, 1.5, 66150),
            (48000, 2.0, 96000),
            (44100, 1.0, 44100),
        ]
        for c in cases {
            let mic = MicCapture(unverifiedDevice: fakeDevice(), sampleRate: c.rate, capacitySeconds: c.seconds)
            XCTAssertEqual(mic.capacityFrames, c.expected)
        }
    }

    // MARK: - Atomic-backed accessors: initial values

    func testIsCapturingStartsFalse() {
        let mic = MicCapture(unverifiedDevice: fakeDevice())
        XCTAssertFalse(mic.isCapturing)
    }

    func testStartHostTimeStartsAtZero() {
        let mic = MicCapture(unverifiedDevice: fakeDevice())
        XCTAssertEqual(mic.startHostTime, 0)
    }

    func testCapturedFramesStartsAtZero() {
        let mic = MicCapture(unverifiedDevice: fakeDevice())
        XCTAssertEqual(mic.capturedFrames, 0)
    }

    // MARK: - beginCapture() at the class level

    func testBeginCaptureSetsIsCapturingTrue() {
        let mic = MicCapture(unverifiedDevice: fakeDevice())
        mic.beginCapture()
        XCTAssertTrue(mic.isCapturing)
    }

    func testBeginCaptureResetsStartHostTimeAndCapturedFrames() {
        let mic = MicCapture(unverifiedDevice: fakeDevice())
        mic.beginCapture()
        // With no IOProc ever running, nothing advances these past their
        // reset values — but beginCapture() must not itself leave stale
        // values behind (it explicitly zeroes both).
        XCTAssertEqual(mic.startHostTime, 0)
        XCTAssertEqual(mic.capturedFrames, 0)
    }

    func testBeginCaptureIsSafeToCallRepeatedlyWithoutHardware() {
        let mic = MicCapture(unverifiedDevice: fakeDevice())
        mic.beginCapture()
        mic.beginCapture()
        mic.beginCapture()
        XCTAssertTrue(mic.isCapturing)
        XCTAssertEqual(mic.capturedFrames, 0)
    }

    // MARK: - withCapturedSamples: borrowing contract in the only reachable (empty) state

    func testWithCapturedSamplesReportsZeroFramesBeforeAnyCapture() {
        let mic = MicCapture(unverifiedDevice: fakeDevice(), sampleRate: 44100, capacitySeconds: 1.0)
        let count = mic.withCapturedSamples { _, count in count }
        XCTAssertEqual(count, 0, "capturedFrames is 0 until an IOProc actually writes samples")
    }

    func testWithCapturedSamplesExposesTheZeroInitializedStorage() {
        let mic = MicCapture(unverifiedDevice: fakeDevice(), sampleRate: 44100, capacitySeconds: 1.0)
        // capturedFrames is 0, but the underlying storage itself was
        // zero-initialized at construction — read a few samples through the
        // pointer directly to confirm the pointer that comes back is real,
        // valid, readable memory of the right content.
        let firstFive = mic.withCapturedSamples { pointer, _ -> [Float] in
            Array(UnsafeBufferPointer(start: pointer, count: 5))
        }
        XCTAssertEqual(firstFive, [0, 0, 0, 0, 0])
    }

    func testWithCapturedSamplesForwardsGenericReturnValue() {
        let mic = MicCapture(unverifiedDevice: fakeDevice())
        struct Marker: Equatable { let value: Int }
        let result = mic.withCapturedSamples { _, _ in Marker(value: 42) }
        XCTAssertEqual(result, Marker(value: 42))
    }

    // MARK: - micCaptureProc: not capturing

    func testProcDoesNothingWhenNotCapturing() {
        let state = makeCaptureState(capacityFrames: 8)
        // capturing defaults to 0 from rt_atomic_alloc(0).
        let input = makeInputList(channels: 2, samples: [9, 9, 9, 9, 9, 9, 9, 9])
        let output = makeUnusedBufferList()
        let ts = makeTimeStamp(hostTime: 111, valid: true)
        defer {
            freeCaptureState(state)
            freeInputList(input)
            freeUnusedBufferList(output)
            freeTimeStamp(ts)
        }

        let status = micCaptureProc(0, ts, input, ts, output, ts, UnsafeMutableRawPointer(state))

        XCTAssertEqual(status, noErr)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.writeIndex), 0)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.startHostTime), 0)
        XCTAssertEqual(storageContents(state), [Float](repeating: 0, count: 8),
                       "nothing should have been copied while capturing == 0")
    }

    // MARK: - micCaptureProc: capturing, first call captures start host time and copies channel 0

    func testProcCapturesStartHostTimeOnFirstCallAndCopiesChannelZeroOnly() {
        let state = makeCaptureState(capacityFrames: 8)
        rt_atomic_store_release(state.pointee.capturing, 1)  // simulates beginCapture()
        // Interleaved stereo: channel 0 = [10, 20, 30, 40], channel 1 = [91, 92, 93, 94].
        let input = makeInputList(channels: 2, samples: [10, 91, 20, 92, 30, 93, 40, 94])
        let output = makeUnusedBufferList()
        let ts = makeTimeStamp(hostTime: 777, valid: true)
        defer {
            freeCaptureState(state)
            freeInputList(input)
            freeUnusedBufferList(output)
            freeTimeStamp(ts)
        }

        let status = micCaptureProc(0, ts, input, ts, output, ts, UnsafeMutableRawPointer(state))

        XCTAssertEqual(status, noErr)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.startHostTime), 777)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.writeIndex), 4)
        XCTAssertEqual(storageContents(state), [10, 20, 30, 40, 0, 0, 0, 0],
                       "only channel 0 is recorded")
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.capturing), 1,
                       "capacity (8) not yet reached after 4 frames")
    }

    // MARK: - micCaptureProc: second call preserves start host time, stops at capacity

    func testProcPreservesStartHostTimeAndStopsCapturingAtCapacity() {
        let state = makeCaptureState(capacityFrames: 8)
        rt_atomic_store_release(state.pointee.capturing, 1)
        defer { freeCaptureState(state) }

        let input1 = makeInputList(channels: 1, samples: [10, 20, 30, 40])
        let output1 = makeUnusedBufferList()
        let ts1 = makeTimeStamp(hostTime: 777, valid: true)
        defer {
            freeInputList(input1)
            freeUnusedBufferList(output1)
            freeTimeStamp(ts1)
        }
        let status1 = micCaptureProc(0, ts1, input1, ts1, output1, ts1, UnsafeMutableRawPointer(state))
        XCTAssertEqual(status1, noErr)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.writeIndex), 4)

        let input2 = makeInputList(channels: 1, samples: [50, 60, 70, 80])
        let output2 = makeUnusedBufferList()
        let ts2 = makeTimeStamp(hostTime: 999_999, valid: true)  // must be ignored
        defer {
            freeInputList(input2)
            freeUnusedBufferList(output2)
            freeTimeStamp(ts2)
        }
        let status2 = micCaptureProc(0, ts2, input2, ts2, output2, ts2, UnsafeMutableRawPointer(state))

        XCTAssertEqual(status2, noErr)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.startHostTime), 777,
                       "start host time must only ever be captured on the very first frame")
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.writeIndex), 8)
        XCTAssertEqual(storageContents(state), [10, 20, 30, 40, 50, 60, 70, 80])
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.capturing), 0,
                       "capacity reached: capture must stop automatically")
    }

    // MARK: - micCaptureProc: clips a call that would overrun capacity

    func testProcClipsWriteToRemainingCapacity() {
        let state = makeCaptureState(capacityFrames: 5)
        rt_atomic_store_release(state.pointee.capturing, 1)
        let input = makeInputList(channels: 1, samples: [1, 2, 3, 4, 5, 6, 7, 8])  // 8 > capacity
        let output = makeUnusedBufferList()
        let ts = makeTimeStamp(hostTime: 42, valid: true)
        defer {
            freeCaptureState(state)
            freeInputList(input)
            freeUnusedBufferList(output)
            freeTimeStamp(ts)
        }

        let status = micCaptureProc(0, ts, input, ts, output, ts, UnsafeMutableRawPointer(state))

        XCTAssertEqual(status, noErr)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.writeIndex), 5,
                       "must clip to capacityFrames, not overrun the storage buffer")
        XCTAssertEqual(storageContents(state), [1, 2, 3, 4, 5])
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.capturing), 0)
    }

    // MARK: - micCaptureProc: invalid host time on the first frame

    func testProcLeavesStateUntouchedWhenHostTimeInvalidOnFirstFrame() {
        let state = makeCaptureState(capacityFrames: 4)
        rt_atomic_store_release(state.pointee.capturing, 1)
        let input = makeInputList(channels: 1, samples: [1, 2, 3, 4])
        let output = makeUnusedBufferList()
        let invalidTs = makeTimeStamp(hostTime: 42, valid: false)
        defer {
            freeCaptureState(state)
            freeInputList(input)
            freeUnusedBufferList(output)
            freeTimeStamp(invalidTs)
        }

        let status = micCaptureProc(0, invalidTs, input, invalidTs, output, invalidTs,
                                    UnsafeMutableRawPointer(state))

        XCTAssertEqual(status, noErr)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.startHostTime), 0)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.writeIndex), 0)
        XCTAssertEqual(storageContents(state), [Float](repeating: 0, count: 4),
                       "nothing should have been copied on an invalid-hostTime first frame")
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.capturing), 1,
                       "capturing must stay armed — this call never got as far as writing anything")

        // A subsequent call with a valid timestamp must still succeed
        // normally — an invalid-hostTime first call must not leave the
        // state stuck.
        let input2 = makeInputList(channels: 1, samples: [5, 6, 7, 8])
        let output2 = makeUnusedBufferList()
        let validTs = makeTimeStamp(hostTime: 55, valid: true)
        defer {
            freeInputList(input2)
            freeUnusedBufferList(output2)
            freeTimeStamp(validTs)
        }
        let status2 = micCaptureProc(0, validTs, input2, validTs, output2, validTs,
                                     UnsafeMutableRawPointer(state))
        XCTAssertEqual(status2, noErr)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.startHostTime), 55)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.writeIndex), 4)
    }

    // MARK: - micCaptureProc: guard / early-return paths (I2, M3)

    /// With no `clientData` there is no state to consult at all — nothing to
    /// assert beyond "did not crash", which is what completing this test
    /// (and the rest of the suite) demonstrates.
    func testProcDoesNothingWhenClientDataIsNil() {
        let input = makeInputList(channels: 2, samples: [9, 9, 9, 9])
        let output = makeUnusedBufferList()
        let ts = makeTimeStamp(hostTime: 1, valid: true)
        defer {
            freeInputList(input)
            freeUnusedBufferList(output)
            freeTimeStamp(ts)
        }

        let status = micCaptureProc(0, ts, input, ts, output, ts, nil)

        XCTAssertEqual(status, noErr)
    }

    /// M3: a deinterleaved (multi-buffer) input device. Nothing is played
    /// from a capture path, so (unlike `clickSourceProc`'s I1) there is no
    /// silencing concern — this just proves state is left untouched rather
    /// than reading (and mis-copying) only the first of several buffers.
    func testProcLeavesStateUntouchedOnMultiBufferInputList() {
        let state = makeCaptureState(capacityFrames: 8)
        rt_atomic_store_release(state.pointee.capturing, 1)
        let input = makeTwoBufferInputList(frames: 4, fill: 9)
        let output = makeUnusedBufferList()
        let ts = makeTimeStamp(hostTime: 1, valid: true)
        defer {
            freeCaptureState(state)
            freeTwoBufferInputList(input)
            freeUnusedBufferList(output)
            freeTimeStamp(ts)
        }

        let status = micCaptureProc(0, ts, input, ts, output, ts, UnsafeMutableRawPointer(state))

        XCTAssertEqual(status, noErr)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.writeIndex), 0)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.startHostTime), 0)
        XCTAssertEqual(storageContents(state), [Float](repeating: 0, count: 8))
    }

    /// M3: `mNumberBuffers == 0`, a distinct edge of the same guard as the
    /// multi-buffer case above.
    func testProcDoesNothingWhenBufferCountIsZero() {
        let state = makeCaptureState(capacityFrames: 8)
        rt_atomic_store_release(state.pointee.capturing, 1)
        let input = makeUnusedBufferList()  // zero-initialized: mNumberBuffers == 0
        let output = makeUnusedBufferList()
        let ts = makeTimeStamp(hostTime: 1, valid: true)
        defer {
            freeCaptureState(state)
            freeUnusedBufferList(input)
            freeUnusedBufferList(output)
            freeTimeStamp(ts)
        }

        let status = micCaptureProc(0, ts, input, ts, output, ts, UnsafeMutableRawPointer(state))

        XCTAssertEqual(status, noErr)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.writeIndex), 0)
        XCTAssertEqual(storageContents(state), [Float](repeating: 0, count: 8))
    }

    /// M3: `mData == nil` on an otherwise well-formed single-buffer list —
    /// CoreAudio is documented to allow a temporarily-unavailable buffer.
    func testProcDoesNothingWhenDataIsNil() {
        let state = makeCaptureState(capacityFrames: 8)
        rt_atomic_store_release(state.pointee.capturing, 1)
        let input = makeInputListWithNilData(channels: 2, frames: 4)
        let output = makeUnusedBufferList()
        let ts = makeTimeStamp(hostTime: 1, valid: true)
        defer {
            freeCaptureState(state)
            freeInputListStructOnly(input)
            freeUnusedBufferList(output)
            freeTimeStamp(ts)
        }

        let status = micCaptureProc(0, ts, input, ts, output, ts, UnsafeMutableRawPointer(state))

        XCTAssertEqual(status, noErr)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.writeIndex), 0)
        XCTAssertEqual(storageContents(state), [Float](repeating: 0, count: 8))
    }

    /// I2: `mNumberChannels == 0` on an otherwise well-formed buffer. Swift
    /// integer division by zero is a hard trap, not a NaN — pre-fix, this
    /// exact test would crash the entire test process rather than fail an
    /// assertion (there is no way to assert-catch a Swift trap in-process;
    /// the fact that this test, and the whole suite, completes normally is
    /// itself part of what proves the guard is in place).
    func testProcDoesNotTrapWhenChannelsIsZero() {
        let state = makeCaptureState(capacityFrames: 8)
        rt_atomic_store_release(state.pointee.capturing, 1)
        let input = makeInputList(channels: 0, samples: [])
        let output = makeUnusedBufferList()
        let ts = makeTimeStamp(hostTime: 1, valid: true)
        defer {
            freeCaptureState(state)
            freeInputList(input)
            freeUnusedBufferList(output)
            freeTimeStamp(ts)
        }

        let status = micCaptureProc(0, ts, input, ts, output, ts, UnsafeMutableRawPointer(state))

        XCTAssertEqual(status, noErr)
        // The absence of a crash here (and of the whole suite) is the
        // assertion. State must still be untouched.
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.writeIndex), 0)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.startHostTime), 0)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.capturing), 1)
    }

    // MARK: - Real-time safety of the rewritten copy loop (Deviation 1)

    /// Calls the real, production `micCaptureProc` closure repeatedly on a
    /// dedicated thread and asserts it allocates nothing once warmed up.
    /// Directly targets the fix in Deviation 1: the brief's
    /// `for frame in 0..<count { storage[index + frame] = source[...] }` was
    /// rewritten to a `while` loop because `Range<Int>` iteration allocates
    /// under `-Onone`. This exercises the actual loop, not a copy of it. See
    /// `ClickSourceTests.testClickSourceProcDoesNotAllocateOnRealTimeThread`
    /// for the full rationale behind this apparatus's shape (raw-pointer
    /// result storage, trap-not-yet-installed warm-up, malloc/free positive
    /// control).
    func testMicCaptureProcDoesNotAllocateOnRealTimeThread() {
        let capacityFrames = 64
        let state = makeCaptureState(capacityFrames: capacityFrames)
        let inputSamples = (0..<(capacityFrames * 2)).map { Float($0) / 128 }
        let input = makeInputList(channels: 2, samples: inputSamples)  // completes in one call
        let output = makeUnusedBufferList()
        let ts = makeTimeStamp(hostTime: 1, valid: true)
        defer {
            freeCaptureState(state)
            freeInputList(input)
            freeUnusedBufferList(output)
            freeTimeStamp(ts)
        }

        // [0] = micCaptureProc call-to-call delta, [1] = malloc/free control.
        let slots = 2
        let measured = UnsafeMutablePointer<UInt32>.allocate(capacity: slots)
        let discarded = UnsafeMutablePointer<UInt32>.allocate(capacity: slots)
        measured.initialize(repeating: 0, count: slots)
        discarded.initialize(repeating: 0, count: slots)
        defer {
            measured.deallocate()
            discarded.deallocate()
        }

        let stateAddress = UInt(bitPattern: state)
        let inputAddress = UInt(bitPattern: input)
        let outputAddress = UInt(bitPattern: output)
        let tsAddress = UInt(bitPattern: ts)
        let measuredAddress = UInt(bitPattern: measured)
        let discardedAddress = UInt(bitPattern: discarded)

        let warmedUp = DispatchSemaphore(value: 0)
        let trapReady = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)

        Thread.detachNewThread {
            let state = UnsafeMutablePointer<CaptureState>(bitPattern: stateAddress)!
            let input = UnsafeMutablePointer<AudioBufferList>(bitPattern: inputAddress)!
            let output = UnsafeMutablePointer<AudioBufferList>(bitPattern: outputAddress)!
            let ts = UnsafeMutablePointer<AudioTimeStamp>(bitPattern: tsAddress)!
            let measured = UnsafeMutablePointer<UInt32>(bitPattern: measuredAddress)!
            let discarded = UnsafeMutablePointer<UInt32>(bitPattern: discardedAddress)!

            // Re-arms (rewinds writeIndex/capturing) before every call so
            // each call takes the copy-loop path, not the cheap
            // not-capturing early return.
            func callProc() {
                rt_atomic_store_release(state.pointee.writeIndex, 0)
                rt_atomic_store_release(state.pointee.capturing, 1)
                _ = micCaptureProc(0, ts, input, ts, output, ts, UnsafeMutableRawPointer(state))
            }

            func measure(into out: UnsafeMutablePointer<UInt32>) {
                callProc()
                let p0 = rt_trap_violation_count()
                callProc()
                let p1 = rt_trap_violation_count()
                out[0] = p1 &- p0

                let ptr = malloc(16)
                let c0 = rt_trap_violation_count()
                free(ptr)
                let c1 = rt_trap_violation_count()
                out[1] = c1 &- c0
            }

            // Entire measured body, run once with the trap NOT YET installed
            // — see ClickSourceTests for why this makes the warm-up safe
            // regardless of what it touches or which thread self-marking lands on.
            measure(into: discarded)
            warmedUp.signal()

            trapReady.wait()
            measure(into: measured)
            done.signal()
        }

        warmedUp.wait()
        rt_trap_reset()
        rt_trap_install()
        trapReady.signal()
        done.wait()
        rt_trap_uninstall()

        XCTAssertFalse(rt_trap_overflowed(),
                       "the marked-thread table must not have overflowed; an untracked " +
                       "thread would make every reading below a vacuous zero")
        XCTAssertEqual(measured[0], 0,
                       "micCaptureProc's copy loop must not allocate on a real-time thread")
        XCTAssertGreaterThan(measured[1], 0,
                             "control: malloc/free is expected to allocate — a zero here " +
                             "would mean the trap is not counting, making measured[0] meaningless")
    }
}
