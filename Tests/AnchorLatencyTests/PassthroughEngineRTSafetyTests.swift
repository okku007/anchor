import CoreAudio
import Darwin
import RTPrimitives
import XCTest
import AnchorRender
@testable import AnchorLatency

/// Regression coverage for the fix to `silenceAllBuffers` in
/// `PassthroughEngine.swift`: it walks an `AudioBufferList`'s flexible-array
/// buffers with `while i < count`, not `for i in 0..<count`, because
/// `Range<Int>` iteration allocates under an unoptimized (`-Onone`, i.e.
/// debug/test) build, and that function runs on the real-time thread via
/// `passthroughOutputProc` (and, as of the Task 7 review fix (I1),
/// `clickSourceProc` in `ClickSource.swift` too). `swift run` builds debug,
/// so the buggy form was live in exactly the configuration the CLI uses.
///
/// `silenceAllBuffers` was `private` when this file was written, reachable
/// only from `passthroughOutputProc`'s channel-mismatch path, which is why
/// this file tests the *rule* instead of calling the function directly:
/// `zeroWhile` below is a byte-for-byte copy of `silenceAllBuffers`'s body,
/// run against a genuine multi-buffer `AudioBufferList` (matching the
/// flexible-array layout `silenceAllBuffers`'s own doc comment describes) on
/// a thread marked real-time via the trap from `RTTrapTests.swift`. The
/// Task 7 review fix made it `internal` instead, so `clickSourceProc` could
/// call it too — access level no longer forces the copy — but the copy is
/// kept here regardless: it isolates this specific regression test from
/// whatever `silenceAllBuffers`'s callers become in the future.
///
/// Two design decisions carry this test, both learned the hard way:
///
/// - **`zeroFor` is a control, not dead code.** It is the pre-fix `for`-loop
///   form, measured in the same run on the same marked thread. Asserting only
///   that the `while` form reads zero would pass just as happily against a
///   trap that had stopped counting — an instrument whose entire output is
///   the number zero needs a positive control in the same breath. Measured on
///   this machine, deterministically across runs: `while` +0 every call;
///   `for` +35 on the cold call and +4 sustained on every call after. The
///   sustained figure is the one that matters for an IOProc, which calls this
///   on every I/O cycle rather than once. The control is asserted only under
///   `#if DEBUG`, since the whole phenomenon is `-Onone`-specific and both
///   forms measure +0 under `-O`.
///
/// - **The measurement apparatus is primed before the thread is marked.**
///   `measure` runs once *unmarked* and its results are discarded, then runs
///   again marked. This is not superstition: an earlier version of this test
///   captured results into a `class` box's stored properties and read +1 with
///   the correct `while`-loop code. Bisecting the measured window attributed
///   that +1 to the *first* `box.field = …` store on the thread, not to the
///   loop — under `-Onone` a class stored-property access goes through
///   dynamic exclusivity enforcement, whose per-thread access record is
///   allocated lazily on first use. That version warmed the loop and the
///   counter read but never the store, so a one-time cost belonging to the
///   apparatus landed inside the window and was charged to the code under
///   test. The fix is structural rather than a bigger warm-up loop: results
///   now go to raw `UnsafeMutablePointer` storage (pointer stores take no
///   exclusivity check at all), and the warm-up executes the entire measured
///   body rather than a subset of it, so no path can stay cold.
///
/// Same constraints as `RTTrapTests.swift` apply: the marked thread's own
/// code must avoid `Range<Int>` iteration except where that is deliberately
/// the thing being measured, and no XCTest assertion runs while the thread is
/// marked — results are read back on this file's own, always-unmarked thread.
final class PassthroughEngineRTSafetyTests: XCTestCase {

    override func setUp() {
        super.setUp()
        rt_trap_reset()
    }

    override func tearDown() {
        rt_trap_uninstall()
        super.tearDown()
    }

    /// Allocates a real, two-buffer `AudioBufferList`. `mBuffers` is the
    /// leading element of a C flexible array whose true length is
    /// `mNumberBuffers`, so a genuine two-buffer list needs storage sized for
    /// two `AudioBuffer`s, not just `sizeof(AudioBufferList)` — same as
    /// CoreAudio hands `passthroughOutputProc` for a deinterleaved device.
    /// Main-thread setup only; never called from the marked thread below.
    private func makeTwoBufferList(fill: Float) -> UnsafeMutablePointer<AudioBufferList> {
        let byteSize = MemoryLayout<AudioBufferList>.stride
            + MemoryLayout<AudioBuffer>.stride
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: byteSize,
            alignment: MemoryLayout<AudioBufferList>.alignment)
        let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        list.pointee.mNumberBuffers = 2

        let frameCounts = [4, 2]
        withUnsafeMutablePointer(to: &list.pointee.mBuffers) { firstBuffer in
            for (i, frameCount) in frameCounts.enumerated() {
                let data = UnsafeMutablePointer<Float>.allocate(capacity: frameCount)
                data.initialize(repeating: fill, count: frameCount)
                firstBuffer[i] = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(frameCount * MemoryLayout<Float>.size),
                    mData: UnsafeMutableRawPointer(data))
            }
        }
        return list
    }

    /// Main-thread teardown counterpart to `makeTwoBufferList`. Never called
    /// from the marked thread.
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

    func testBufferZeroingWhileLoopDoesNotAllocateOnRealTimeThread() {
        rt_trap_install()
        defer { rt_trap_uninstall() }

        // `whileList` and `forList` are exercised by both the discarded
        // warm-up pass and the measured pass. `verifyList` is zeroed exactly
        // once, after the measurement, so the correctness assertion at the
        // end cannot be satisfied by the warm-up instead.
        let whileList = makeTwoBufferList(fill: 1)
        let forList = makeTwoBufferList(fill: 1)
        let verifyList = makeTwoBufferList(fill: 1)
        defer {
            freeTwoBufferList(whileList)
            freeTwoBufferList(forList)
            freeTwoBufferList(verifyList)
        }

        // [0] noise floor, [1] while-loop delta, [2] for-loop delta. Raw
        // storage, allocated here on the main thread: writing through an
        // UnsafeMutablePointer takes no dynamic exclusivity check, so the
        // recording itself cannot contribute a count (see the note above).
        let slots = 3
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
        let whileAddress = UInt(bitPattern: whileList)
        let forAddress = UInt(bitPattern: forList)
        let verifyAddress = UInt(bitPattern: verifyList)
        let measuredAddress = UInt(bitPattern: measured)
        let discardedAddress = UInt(bitPattern: discarded)

        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            let whileList = UnsafeMutablePointer<AudioBufferList>(bitPattern: whileAddress)!
            let forList = UnsafeMutablePointer<AudioBufferList>(bitPattern: forAddress)!
            let verifyList = UnsafeMutablePointer<AudioBufferList>(bitPattern: verifyAddress)!
            let measured = UnsafeMutablePointer<UInt32>(bitPattern: measuredAddress)!
            let discarded = UnsafeMutablePointer<UInt32>(bitPattern: discardedAddress)!

            /// Byte-for-byte copy of the fixed `silenceAllBuffers`'s body.
            func zeroWhile(_ list: UnsafeMutablePointer<AudioBufferList>) {
                let count = Int(list.pointee.mNumberBuffers)
                withUnsafeMutablePointer(to: &list.pointee.mBuffers) { firstBuffer in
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

            /// The pre-fix form, identical in every other respect. Present as
            /// a positive control, so a zero from `zeroWhile` is a
            /// measurement rather than evidence the trap stopped counting.
            func zeroFor(_ list: UnsafeMutablePointer<AudioBufferList>) {
                let count = Int(list.pointee.mNumberBuffers)
                withUnsafeMutablePointer(to: &list.pointee.mBuffers) { firstBuffer in
                    for i in 0..<count {
                        let buffer = firstBuffer[i]
                        if let data = buffer.mData {
                            memset(data, 0, Int(buffer.mDataByteSize))
                        }
                    }
                }
            }

            /// The whole measured window, start to finish. Run once unmarked
            /// to pay every one-time `-Onone` cost on this thread, then again
            /// marked — so the second run measures per-call cost only.
            ///
            /// Each pattern gets a discarded call before its measured one:
            /// the `for` form costs +35 on its cold call and +4 sustained
            /// afterwards, and the sustained figure is what an IOProc
            /// actually pays on every I/O cycle.
            func measure(into out: UnsafeMutablePointer<UInt32>) {
                let n0 = rt_trap_violation_count()
                let n1 = rt_trap_violation_count()
                out[0] = n1 &- n0

                zeroWhile(whileList)
                let w0 = rt_trap_violation_count()
                zeroWhile(whileList)
                let w1 = rt_trap_violation_count()
                out[1] = w1 &- w0

                zeroFor(forList)
                let f0 = rt_trap_violation_count()
                zeroFor(forList)
                let f1 = rt_trap_violation_count()
                out[2] = f1 &- f0
            }

            measure(into: discarded)
            rt_trap_mark_current_thread_realtime()
            measure(into: measured)
            zeroWhile(verifyList)

            done.signal()
        }
        done.wait()

        XCTAssertFalse(rt_trap_overflowed(),
                       "the marked-thread table must not have overflowed; an untracked " +
                       "thread would make every reading below a vacuous zero")

        XCTAssertEqual(measured[0], 0,
                       "noise floor: two back-to-back counter reads must not allocate, " +
                       "or nothing measured between them means anything")

        XCTAssertEqual(measured[1], 0,
                       "the while-loop buffer-zeroing pattern used by silenceAllBuffers " +
                       "must not allocate on a real-time thread")

        #if DEBUG
        // Positive control. Under -Onone the pre-fix `for` form allocates; if
        // this reads zero the trap is not counting, and measured[1]'s zero
        // proves nothing. Under -O both forms are +0, so this is debug-only.
        XCTAssertGreaterThan(measured[2], 0,
                             "control: the pre-fix for-loop form is expected to allocate " +
                             "under -Onone — a zero here means the trap is not counting, " +
                             "which would make the while-loop result above meaningless")
        #endif

        withUnsafeMutablePointer(to: &verifyList.pointee.mBuffers) { firstBuffer in
            for i in 0..<2 {
                let buffer = firstBuffer[i]
                let data = buffer.mData!.assumingMemoryBound(to: Float.self)
                let frameCount = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
                XCTAssertEqual(Array(UnsafeBufferPointer(start: data, count: frameCount)),
                               [Float](repeating: 0, count: frameCount),
                               "buffer \(i) should have been zeroed")
            }
        }
    }

    func testRenderingOutputProcDoesNotAllocate() throws {
        // Deliberately exercises the wired path rather than renderBinaural alone:
        // Task 5 proved the render core is clean, this proves the wiring is.
        let url = try XCTUnwrap(hrirResourceURL(), "run tools/hrir-convert.py first (Task 6)")
        let table = try HRIRTable(contentsOf: url)
        let handoff = makeOrientationHandoff()
        defer { destroyOrientationHandoff(handoff) }
        let renderState = makeBinauralState(table: table, handoff: handoff,
                                            sourceAzimuthsDeg: [-30, 30], maxFrames: 512)
        defer { destroyBinauralState(renderState) }

        let ring = makeRingBuffer(capacityFrames: 16384, channels: 2)
        defer { destroyRingBuffer(ring) }
        let filler = [Float](repeating: 0.05, count: 1024)
        filler.withUnsafeBufferPointer { _ = ringWrite(ring, $0.baseAddress!, 512) }

        var state = PassthroughState(
            ring: ring, channels: 2,
            procTicksTotal: rt_atomic_alloc(0), procTicksMax: rt_atomic_alloc(0),
            procCalls: rt_atomic_alloc(0),
            framesIn: rt_atomic_alloc(0), framesOut: rt_atomic_alloc(0),
            render: renderState)
        defer {
            rt_atomic_free(state.procTicksTotal); rt_atomic_free(state.procTicksMax)
            rt_atomic_free(state.procCalls)
            rt_atomic_free(state.framesIn); rt_atomic_free(state.framesOut)
        }

        var output = [Float](repeating: 0, count: 512 * 2)
        output.withUnsafeMutableBufferPointer { buffer in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2,
                                      mDataByteSize: UInt32(512 * 2 * 4),
                                      mData: buffer.baseAddress))
            withUnsafeMutablePointer(to: &state) { statePointer in
                withUnsafeMutablePointer(to: &list) { listPointer in
                    var timestamp = AudioTimeStamp()
                    rt_trap_install()
                    rt_trap_reset()
                    var i = 0
                    while i < 50 {
                        publishOrientation(handoff,
                                           quaternionFromAxisAngle(0, 0, Float(i) * 0.02))
                        filler.withUnsafeBufferPointer { _ = ringWrite(ring, $0.baseAddress!, 512) }
                        // `inInputData` is non-optional in AudioDeviceIOProc and
                        // unused by the output proc, so the output list stands in.
                        _ = passthroughOutputProc(0, &timestamp, listPointer, &timestamp,
                                                  listPointer, &timestamp, statePointer)
                        i += 1
                    }
                    let violations = rt_trap_violation_count()
                    let overflowed = rt_trap_overflowed()
                    rt_trap_uninstall()
                    XCTAssertFalse(overflowed)
                    XCTAssertEqual(violations, 0,
                                   "allocation on the audio thread with rendering wired in")
                }
            }
        }
    }
}
