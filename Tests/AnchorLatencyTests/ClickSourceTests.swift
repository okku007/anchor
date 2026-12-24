import CoreAudio
import Darwin
import RTPrimitives
import XCTest
@testable import AnchorLatency

/// Hardware-free coverage for `ClickSource`. Nothing in this file registers
/// an IOProc against a real device, calls `AudioDeviceStart`, or opens an
/// audio stream — `start()` is never called anywhere below, and the one test
/// that calls the public, throwing `init(device:sampleRate:chirp:)` does so
/// specifically to prove it *fails* against an unreachable device, never to
/// get a working instance from it.
///
/// Two layers of coverage:
///
/// - **Class-level** (`ClickSource`'s own public API): construction/teardown,
///   the atomic-backed accessors' initial values, and that `fire()`/`stop()`
///   are safe to call without ever starting hardware IO. This is what a
///   caller of `ClickSource` actually sees.
/// - **Proc-level** (`clickSourceProc`, `ClickState`): both are `internal`
///   (not `private`), reachable from this file via `@testable import`, so
///   the real production IOProc closure can be called directly against a
///   hand-built `ClickState` and a synthetic `AudioBufferList`/`AudioTimeStamp`
///   — no device required. This is the only way to exercise `fire()`'s actual
///   effect (arming, host-time capture, the fill loop, wraparound) since
///   `ClickSource.statePointer` is `private` and there is no other way to
///   drive the class's own internal state without real IO.
///
/// **Task 7 review fix, I3:** the public initializer now sets and verifies
/// the device's sample rate before doing anything else (matching
/// `PassthroughEngine.init`), which means it can no longer succeed against a
/// fake device ID — there is no such thing as a hardware-free *successful*
/// call to it any more (`PassthroughEngine.init` has had this same property,
/// untested for exactly this reason, since it was written). The class-level
/// tests below that need a *working* instance construct one via
/// `ClickSource(unverifiedDevice:chirp:)` instead — an `internal`,
/// non-throwing initializer that skips the CoreAudio rate check entirely.
/// It is invisible outside this module (the `anchor` executable target
/// only ever sees `public` API), reachable only from `@testable import` or
/// another file inside `AnchorLatency` itself, and documented at its
/// declaration as test-only. `testInitThrowsSampleRateDidNotConvergeForUnreachableDevice`
/// below is what proves the *public* initializer's new rate-check fires.
final class ClickSourceTests: XCTestCase {

    // MARK: - Fixtures

    private func fakeDevice(id: AudioObjectID = 9_999_999) -> AudioDeviceInfo {
        AudioDeviceInfo(
            id: id, uid: "fake-uid", name: "Fake Output",
            inputChannels: 0, outputChannels: 2,
            nominalSampleRate: 44100, availableSampleRates: [44100],
            latencyFrames: 0, safetyOffsetFrames: 0,
            streamLatencyFrames: 0, bufferFrameSize: 0
        )
    }

    // MARK: - Proc-level fixtures (bypass the class; ClickState fields are internal)

    private func makeClickState(chirp: [Float]) -> UnsafeMutablePointer<ClickState> {
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: chirp.count)
        buffer.initialize(from: chirp, count: chirp.count)
        let position = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        position.initialize(to: 0)
        let state = ClickState(
            chirp: buffer, chirpFrames: chirp.count, position: position,
            armed: rt_atomic_alloc(0), emitHostTime: rt_atomic_alloc(0),
            firedCount: rt_atomic_alloc(0))
        let pointer = UnsafeMutablePointer<ClickState>.allocate(capacity: 1)
        pointer.initialize(to: state)
        return pointer
    }

    private func freeClickState(_ pointer: UnsafeMutablePointer<ClickState>) {
        let state = pointer.pointee
        state.chirp.deinitialize(count: state.chirpFrames)
        state.chirp.deallocate()
        state.position.deinitialize(count: 1)
        state.position.deallocate()
        rt_atomic_free(state.armed)
        rt_atomic_free(state.emitHostTime)
        rt_atomic_free(state.firedCount)
        pointer.deinitialize(count: 1)
        pointer.deallocate()
    }

    /// A genuine single-buffer `AudioBufferList` with `frames * channels`
    /// interleaved samples, matching what CoreAudio hands `clickSourceProc`.
    private func makeBufferList(frames: Int, channels: Int,
                                fill: Float = -1) -> UnsafeMutablePointer<AudioBufferList> {
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<AudioBufferList>.stride,
            alignment: MemoryLayout<AudioBufferList>.alignment)
        let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        list.pointee.mNumberBuffers = 1
        let sampleCount = frames * channels
        let data = UnsafeMutablePointer<Float>.allocate(capacity: sampleCount)
        data.initialize(repeating: fill, count: sampleCount)
        list.pointee.mBuffers = AudioBuffer(
            mNumberChannels: UInt32(channels),
            mDataByteSize: UInt32(sampleCount * MemoryLayout<Float>.size),
            mData: UnsafeMutableRawPointer(data))
        return list
    }

    private func freeBufferList(_ list: UnsafeMutablePointer<AudioBufferList>) {
        let buffer = list.pointee.mBuffers
        if let data = buffer.mData {
            let typed = data.assumingMemoryBound(to: Float.self)
            typed.deinitialize(count: Int(buffer.mDataByteSize) / MemoryLayout<Float>.size)
            typed.deallocate()
        }
        UnsafeMutableRawPointer(list).deallocate()
    }

    /// A zeroed, unused `AudioBufferList` for the parameter `clickSourceProc`
    /// never dereferences (`inInputData`), which nonetheless must be a valid
    /// pointer because the C signature is non-optional.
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
    /// output device presents. `mBuffers` is the leading element of a C
    /// flexible array whose true length is `mNumberBuffers`, so this needs
    /// storage sized for two `AudioBuffer`s, not just
    /// `sizeof(AudioBufferList)` — same technique as
    /// `PassthroughEngineRTSafetyTests.makeTwoBufferList`.
    private func makeTwoBufferList(frames: Int, fill: Float) -> UnsafeMutablePointer<AudioBufferList> {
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

    private func freeTwoBufferList(_ list: UnsafeMutablePointer<AudioBufferList>) {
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
    private func makeBufferListWithNilData(channels: Int,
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

    private func freeBufferListStructOnly(_ list: UnsafeMutablePointer<AudioBufferList>) {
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

    /// A pathological-but-real-world-representable buffer: `mNumberChannels
    /// == 0` (the condition the I2 guard exists to survive) alongside a
    /// **non-zero** `mDataByteSize` and prefilled, non-nil `mData` —
    /// deliberately decoupled from `makeBufferList`'s `frames * channels`
    /// sizing, which collapses to a zero-byte buffer at `channels == 0` and
    /// so can never exercise the silencing path (Task 7 review round 2,
    /// NEW-2). Reusable with `freeBufferList`/`interleaved` since both size
    /// off `mDataByteSize`, not `mNumberChannels`.
    private func makeZeroChannelNonEmptyBufferList(byteCount: Int,
                                                   fill: Float) -> UnsafeMutablePointer<AudioBufferList> {
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<AudioBufferList>.stride,
            alignment: MemoryLayout<AudioBufferList>.alignment)
        let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        list.pointee.mNumberBuffers = 1
        let floatCount = byteCount / MemoryLayout<Float>.size
        let data = UnsafeMutablePointer<Float>.allocate(capacity: floatCount)
        data.initialize(repeating: fill, count: floatCount)
        list.pointee.mBuffers = AudioBuffer(
            mNumberChannels: 0,
            mDataByteSize: UInt32(byteCount),
            mData: UnsafeMutableRawPointer(data))
        return list
    }

    private func interleaved(_ list: UnsafeMutablePointer<AudioBufferList>) -> [Float] {
        let buffer = list.pointee.mBuffers
        let data = buffer.mData!.assumingMemoryBound(to: Float.self)
        return Array(UnsafeBufferPointer(start: data,
                                         count: Int(buffer.mDataByteSize) / MemoryLayout<Float>.size))
    }

    // MARK: - Construction / teardown (via the test-only, unverified initializer)

    func testUnverifiedInitSetsChirpFrames() {
        let source = ClickSource(unverifiedDevice: fakeDevice(), chirp: [0.1, 0.2, 0.3, 0.4, 0.5])
        XCTAssertEqual(source.chirpFrames, 5)
    }

    func testDeinitWithoutStartDoesNotCrash() {
        var source: ClickSource? = ClickSource(unverifiedDevice: fakeDevice(), chirp: [0.5, 0.5])
        source = nil
        XCTAssertNil(source)
    }

    func testStopBeforeStartIsANoOp() {
        let source = ClickSource(unverifiedDevice: fakeDevice(), chirp: [0.5, 0.5])
        // procID is nil the whole time here, so this never calls into
        // CoreAudio at all (see the `if let procID` gate in ClickSource.stop()).
        source.stop()
        source.stop()
        XCTAssertEqual(source.firedCount, 0)
    }

    // MARK: - I3: the public initializer's new sample-rate verification

    /// Proves the fix for I3 (Task 7 review): the public initializer now
    /// sets and verifies the device's nominal sample rate before doing
    /// anything else, exactly like `PassthroughEngine.init`. A device ID
    /// that cannot be described by the HAL can never converge, so this must
    /// throw `sampleRateDidNotConverge` rather than silently succeed with an
    /// unverified rate. Runs the real polling loop (`waitForSampleRateConvergence`'s
    /// default 20 attempts x 50ms), so this test takes about a second — that
    /// cost is inherent to testing the real convergence-failure path
    /// hardware-free, not a bug in the test.
    func testInitThrowsSampleRateDidNotConvergeForUnreachableDevice() {
        let device = fakeDevice()
        XCTAssertThrowsError(try ClickSource(device: device, chirp: [0.1, 0.2, 0.3])) { error in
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

    // MARK: - Atomic-backed accessors: initial values

    func testEmitHostTimeStartsAtZero() {
        let source = ClickSource(unverifiedDevice: fakeDevice(), chirp: [0.1, 0.2])
        XCTAssertEqual(source.emitHostTime, 0)
    }

    func testFiredCountStartsAtZero() {
        let source = ClickSource(unverifiedDevice: fakeDevice(), chirp: [0.1, 0.2])
        XCTAssertEqual(source.firedCount, 0)
    }

    // MARK: - fire() at the class level

    func testFireIsSafeToCallRepeatedlyWithoutHardware() {
        let source = ClickSource(unverifiedDevice: fakeDevice(), chirp: [0.1, 0.2, 0.3])
        source.fire()
        source.fire()
        // With no IOProc ever running, nothing consumes the arm request:
        // emitHostTime/firedCount must stay at their initial values.
        XCTAssertEqual(source.emitHostTime, 0)
        XCTAssertEqual(source.firedCount, 0)
    }

    // MARK: - chirpFrames arithmetic

    func testChirpFramesMatchesInputArrayCountForVariousSizes() {
        for count in [1, 2, 8, 441] {
            let chirp = [Float](repeating: 0.1, count: count)
            let source = ClickSource(unverifiedDevice: fakeDevice(), chirp: chirp)
            XCTAssertEqual(source.chirpFrames, count)
        }
    }

    // MARK: - clickSourceProc: unarmed path

    func testProcZerosOutputBufferButLeavesStateUntouchedWhenUnarmed() {
        let state = makeClickState(chirp: [1, 1, 1, 1])
        // armed defaults to 0 from rt_atomic_alloc(0).
        let output = makeBufferList(frames: 4, channels: 2, fill: 0.75)
        let input = makeUnusedBufferList()
        let ts = makeTimeStamp(hostTime: 5000, valid: true)
        defer {
            freeClickState(state)
            freeBufferList(output)
            freeUnusedBufferList(input)
            freeTimeStamp(ts)
        }

        let status = clickSourceProc(0, ts, input, ts, output, ts, UnsafeMutableRawPointer(state))

        XCTAssertEqual(status, noErr)
        // The buffer is memset to 0 unconditionally, before the armed check.
        XCTAssertEqual(interleaved(output), [Float](repeating: 0, count: 8))
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.emitHostTime), 0)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.firedCount), 0)
        XCTAssertEqual(state.pointee.position.pointee, 0)
    }

    // MARK: - clickSourceProc: armed, single-call completion

    func testProcFillsChirpAndCapturesEmitHostTimeWhenArmedInSingleCall() {
        let chirp: [Float] = [0.1, 0.2, 0.3]
        let state = makeClickState(chirp: chirp)
        rt_atomic_store_release(state.pointee.armed, 1)  // simulates fire()
        let output = makeBufferList(frames: 8, channels: 2)  // bigger than the chirp
        let input = makeUnusedBufferList()
        let ts = makeTimeStamp(hostTime: 123_456, valid: true)
        defer {
            freeClickState(state)
            freeBufferList(output)
            freeUnusedBufferList(input)
            freeTimeStamp(ts)
        }

        let status = clickSourceProc(0, ts, input, ts, output, ts, UnsafeMutableRawPointer(state))

        XCTAssertEqual(status, noErr)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.emitHostTime), 123_456)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.firedCount), 1)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.armed), 0,
                       "armed must clear once the emit timestamp has been captured")
        XCTAssertEqual(state.pointee.position.pointee, 0,
                       "position must wrap back to 0 once the whole chirp has gone out")

        let samples = interleaved(output)
        // Each chirp sample duplicated across both channels for 3 frames,
        // then silence for the remaining 5 frames.
        let expected: [Float] = [0.1, 0.1, 0.2, 0.2, 0.3, 0.3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        XCTAssertEqual(samples, expected)
    }

    // MARK: - clickSourceProc: spans multiple calls

    func testProcSpansMultipleCallsBeforeCompletingChirp() {
        let chirp: [Float] = [1, 2, 3, 4, 5, 6]
        let state = makeClickState(chirp: chirp)
        rt_atomic_store_release(state.pointee.armed, 1)
        defer { freeClickState(state) }

        // First call: buffer holds only 4 of the 6 chirp frames.
        let output1 = makeBufferList(frames: 4, channels: 1)
        let input1 = makeUnusedBufferList()
        let ts1 = makeTimeStamp(hostTime: 500, valid: true)
        defer {
            freeBufferList(output1)
            freeUnusedBufferList(input1)
            freeTimeStamp(ts1)
        }
        let status1 = clickSourceProc(0, ts1, input1, ts1, output1, ts1, UnsafeMutableRawPointer(state))
        XCTAssertEqual(status1, noErr)
        XCTAssertEqual(interleaved(output1), [1, 2, 3, 4])
        XCTAssertEqual(state.pointee.position.pointee, 4)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.emitHostTime), 500)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.firedCount), 0,
                       "chirp is not finished yet")
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.armed), 0)

        // Second call: a different timestamp, which must be ignored because
        // position != 0 skips the "if position == 0" timestamp-capture branch
        // entirely.
        let output2 = makeBufferList(frames: 4, channels: 1)
        let input2 = makeUnusedBufferList()
        let ts2 = makeTimeStamp(hostTime: 999_999, valid: true)
        defer {
            freeBufferList(output2)
            freeUnusedBufferList(input2)
            freeTimeStamp(ts2)
        }
        let status2 = clickSourceProc(0, ts2, input2, ts2, output2, ts2, UnsafeMutableRawPointer(state))
        XCTAssertEqual(status2, noErr)
        // Remaining 2 chirp samples, then 2 frames of silence.
        XCTAssertEqual(interleaved(output2), [5, 6, 0, 0])
        XCTAssertEqual(state.pointee.position.pointee, 0, "wraps once the chirp completes")
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.emitHostTime), 500,
                       "the mid-chirp call must not overwrite the original emit timestamp")
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.firedCount), 1)
    }

    // MARK: - clickSourceProc: invalid host time on the arming call

    func testProcLeavesArmedSetAndDoesNotEmitWhenHostTimeInvalid() {
        let chirp: [Float] = [1, 2, 3]
        let state = makeClickState(chirp: chirp)
        rt_atomic_store_release(state.pointee.armed, 1)
        defer { freeClickState(state) }

        let output1 = makeBufferList(frames: 8, channels: 1, fill: -1)
        let input1 = makeUnusedBufferList()
        let invalidTs = makeTimeStamp(hostTime: 42, valid: false)
        defer {
            freeBufferList(output1)
            freeUnusedBufferList(input1)
            freeTimeStamp(invalidTs)
        }
        let status1 = clickSourceProc(0, invalidTs, input1, invalidTs, output1, invalidTs,
                                      UnsafeMutableRawPointer(state))
        XCTAssertEqual(status1, noErr)
        // Buffer was memset before the host-time check, so it reads silent,
        // but the chirp itself was never written.
        XCTAssertEqual(interleaved(output1), [Float](repeating: 0, count: 8))
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.emitHostTime), 0)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.armed), 1,
                       "armed must stay set — this call never got as far as clearing it")
        XCTAssertEqual(state.pointee.position.pointee, 0)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.firedCount), 0)

        // A subsequent call with a valid timestamp must still succeed
        // normally — an invalid-hostTime call must not leave the state stuck.
        let output2 = makeBufferList(frames: 8, channels: 1)
        let input2 = makeUnusedBufferList()
        let validTs = makeTimeStamp(hostTime: 77, valid: true)
        defer {
            freeBufferList(output2)
            freeUnusedBufferList(input2)
            freeTimeStamp(validTs)
        }
        let status2 = clickSourceProc(0, validTs, input2, validTs, output2, validTs,
                                      UnsafeMutableRawPointer(state))
        XCTAssertEqual(status2, noErr)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.emitHostTime), 77)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.firedCount), 1)
    }

    // MARK: - clickSourceProc: guard / early-return paths (I1, I2, M3)

    /// I1: with no `clientData`, there is no state to consult, but the
    /// output buffer must still be silenced rather than left playing
    /// whatever stale bytes the HAL had in it. Pre-fix, this test fails:
    /// the old code returned `noErr` without touching `outOutputData` at all.
    func testProcSilencesOutputWhenClientDataIsNil() {
        let output = makeBufferList(frames: 4, channels: 2, fill: 0.9)
        let input = makeUnusedBufferList()
        let ts = makeTimeStamp(hostTime: 1, valid: true)
        defer {
            freeBufferList(output)
            freeUnusedBufferList(input)
            freeTimeStamp(ts)
        }

        let status = clickSourceProc(0, ts, input, ts, output, ts, nil)

        XCTAssertEqual(status, noErr)
        XCTAssertEqual(interleaved(output), [Float](repeating: 0, count: 8))
    }

    /// I1: a deinterleaved (multi-buffer) device. Pre-fix, the chirp is
    /// never emitted for such a device AND the stale buffer contents are
    /// left untouched — this test fails pre-fix on the second assertion.
    func testProcSilencesBothBuffersOnMultiBufferOutputList() {
        let state = makeClickState(chirp: [1, 1, 1])
        rt_atomic_store_release(state.pointee.armed, 1)
        let output = makeTwoBufferList(frames: 4, fill: 0.6)
        let input = makeUnusedBufferList()
        let ts = makeTimeStamp(hostTime: 1, valid: true)
        defer {
            freeClickState(state)
            freeTwoBufferList(output)
            freeUnusedBufferList(input)
            freeTimeStamp(ts)
        }

        let status = clickSourceProc(0, ts, input, ts, output, ts, UnsafeMutableRawPointer(state))

        XCTAssertEqual(status, noErr)
        withUnsafeMutablePointer(to: &output.pointee.mBuffers) { firstBuffer in
            for i in 0..<2 {
                let data = firstBuffer[i].mData!.assumingMemoryBound(to: Float.self)
                let count = Int(firstBuffer[i].mDataByteSize) / MemoryLayout<Float>.size
                XCTAssertEqual(Array(UnsafeBufferPointer(start: data, count: count)),
                               [Float](repeating: 0, count: count),
                               "buffer \(i) should have been silenced")
            }
        }
        // Nothing in state should have advanced — the guard returns before
        // any of it is touched.
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.emitHostTime), 0)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.firedCount), 0)
    }

    /// I1 / M3: `mNumberBuffers == 0` is a distinct edge of the same guard —
    /// no buffer exists to silence, so this is really a no-crash test.
    func testProcDoesNotCrashWhenBufferCountIsZero() {
        let state = makeClickState(chirp: [1, 1, 1])
        rt_atomic_store_release(state.pointee.armed, 1)
        let output = makeUnusedBufferList()  // zero-initialized: mNumberBuffers == 0
        let input = makeUnusedBufferList()
        let ts = makeTimeStamp(hostTime: 1, valid: true)
        defer {
            freeClickState(state)
            freeUnusedBufferList(output)
            freeUnusedBufferList(input)
            freeTimeStamp(ts)
        }

        let status = clickSourceProc(0, ts, input, ts, output, ts, UnsafeMutableRawPointer(state))

        XCTAssertEqual(status, noErr)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.emitHostTime), 0)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.firedCount), 0)
    }

    /// I1 / M3: `mData == nil` on an otherwise well-formed single-buffer
    /// list — CoreAudio is documented to allow a temporarily-unavailable
    /// buffer. Nothing to silence (no pointer to write through), so again a
    /// no-crash + state-untouched test.
    func testProcDoesNotCrashWhenDataIsNil() {
        let state = makeClickState(chirp: [1, 1, 1])
        rt_atomic_store_release(state.pointee.armed, 1)
        let output = makeBufferListWithNilData(channels: 2, frames: 4)
        let input = makeUnusedBufferList()
        let ts = makeTimeStamp(hostTime: 1, valid: true)
        defer {
            freeClickState(state)
            freeBufferListStructOnly(output)
            freeUnusedBufferList(input)
            freeTimeStamp(ts)
        }

        let status = clickSourceProc(0, ts, input, ts, output, ts, UnsafeMutableRawPointer(state))

        XCTAssertEqual(status, noErr)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.emitHostTime), 0)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.firedCount), 0)
    }

    /// I2: `mNumberChannels == 0` on an otherwise well-formed buffer. Swift
    /// integer division by zero is a hard trap, not a NaN — pre-fix, this
    /// exact test would crash the entire test process rather than fail an
    /// assertion (there is no way to assert-catch a Swift trap in-process;
    /// the fact that this test, and the whole suite, completes normally is
    /// itself part of what proves the guard is in place).
    ///
    /// The fixture uses `makeZeroChannelNonEmptyBufferList`, not
    /// `makeBufferList(channels: 0)`: the latter's `sampleCount = frames *
    /// channels` collapses to a zero-byte buffer at `channels == 0`, so
    /// `silenceAllBuffers` would memset zero bytes and there would be
    /// nothing to read back — a silencing claim the test could not actually
    /// earn (Task 7 review round 2, NEW-2). Giving the fixture a non-zero
    /// `mDataByteSize` and prefilled data makes this genuinely verify that
    /// I1's silencing extends to this guard, matching the test's name.
    func testProcSilencesOutputAndDoesNotTrapWhenChannelsIsZero() {
        let state = makeClickState(chirp: [1, 1, 1])
        rt_atomic_store_release(state.pointee.armed, 1)
        let output = makeZeroChannelNonEmptyBufferList(byteCount: 16, fill: 0.5)
        let input = makeUnusedBufferList()
        let ts = makeTimeStamp(hostTime: 1, valid: true)
        defer {
            freeClickState(state)
            freeBufferList(output)
            freeUnusedBufferList(input)
            freeTimeStamp(ts)
        }

        let status = clickSourceProc(0, ts, input, ts, output, ts, UnsafeMutableRawPointer(state))

        XCTAssertEqual(status, noErr)
        XCTAssertEqual(interleaved(output), [Float](repeating: 0, count: 4),
                       "mDataByteSize must be silenced even though mNumberChannels == 0")
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.emitHostTime), 0)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.firedCount), 0)
        XCTAssertEqual(rt_atomic_load_acquire(state.pointee.armed), 1)
    }

    // MARK: - Real-time safety of the rewritten fill loop (Deviation 1)

    /// Calls the real, production `clickSourceProc` closure repeatedly on a
    /// dedicated thread and asserts it allocates nothing once warmed up.
    /// Directly targets the fix in Deviation 1: the brief's `for frame in
    /// 0..<count { for channel in 0..<channels { ... } }` was rewritten to
    /// nested `while` loops because `Range<Int>` iteration allocates under
    /// `-Onone`. This exercises the actual nested loop, not a copy of it.
    ///
    /// Follows the rules learned in `PassthroughEngineRTSafetyTests.swift`:
    /// results go into raw `UnsafeMutablePointer` storage (a class
    /// stored-property store would itself allocate on first touch under
    /// `-Onone`'s dynamic exclusivity enforcement); the whole measured body
    /// runs once before the trap is even installed, so nothing from that
    /// warm-up pass can be counted regardless of what it touches; and a
    /// `malloc`/`free` positive control proves a zero reading is a real
    /// measurement rather than a dead detector.
    func testClickSourceProcDoesNotAllocateOnRealTimeThread() {
        let chirp: [Float] = (0..<32).map { Float($0) / 32 }
        let state = makeClickState(chirp: chirp)
        let output = makeBufferList(frames: 64, channels: 2)  // completes in one call
        let input = makeUnusedBufferList()
        let ts = makeTimeStamp(hostTime: 1, valid: true)
        defer {
            freeClickState(state)
            freeBufferList(output)
            freeUnusedBufferList(input)
            freeTimeStamp(ts)
        }

        // [0] = clickSourceProc call-to-call delta, [1] = malloc/free control.
        let slots = 2
        let measured = UnsafeMutablePointer<UInt32>.allocate(capacity: slots)
        let discarded = UnsafeMutablePointer<UInt32>.allocate(capacity: slots)
        measured.initialize(repeating: 0, count: slots)
        discarded.initialize(repeating: 0, count: slots)
        defer {
            measured.deallocate()
            discarded.deallocate()
        }

        // Pointers are not Sendable; hand the detached thread bit patterns
        // and reconstruct them there. Safe because every allocation above
        // outlives `done.wait()` below via the `defer`s.
        let stateAddress = UInt(bitPattern: state)
        let outputAddress = UInt(bitPattern: output)
        let inputAddress = UInt(bitPattern: input)
        let tsAddress = UInt(bitPattern: ts)
        let measuredAddress = UInt(bitPattern: measured)
        let discardedAddress = UInt(bitPattern: discarded)

        let warmedUp = DispatchSemaphore(value: 0)
        let trapReady = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)

        Thread.detachNewThread {
            let state = UnsafeMutablePointer<ClickState>(bitPattern: stateAddress)!
            let output = UnsafeMutablePointer<AudioBufferList>(bitPattern: outputAddress)!
            let input = UnsafeMutablePointer<AudioBufferList>(bitPattern: inputAddress)!
            let ts = UnsafeMutablePointer<AudioTimeStamp>(bitPattern: tsAddress)!
            let measured = UnsafeMutablePointer<UInt32>(bitPattern: measuredAddress)!
            let discarded = UnsafeMutablePointer<UInt32>(bitPattern: discardedAddress)!

            // Re-arms and rewinds position before every call so each call
            // takes the fill-loop path (not the cheap unarmed early return).
            func callProc() {
                rt_atomic_store_release(state.pointee.armed, 1)
                state.pointee.position.pointee = 0
                _ = clickSourceProc(0, ts, input, ts, output, ts, UnsafeMutableRawPointer(state))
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

            // Entire measured body, run once with the trap NOT YET installed:
            // nothing this pass touches (dyld stubs, generic specialization,
            // clickSourceProc's own self-marking) can be counted, by
            // construction, regardless of what it allocates.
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
                       "clickSourceProc's fill loop must not allocate on a real-time thread")
        XCTAssertGreaterThan(measured[1], 0,
                             "control: malloc/free is expected to allocate — a zero here " +
                             "would mean the trap is not counting, making measured[0] meaningless")
    }
}
