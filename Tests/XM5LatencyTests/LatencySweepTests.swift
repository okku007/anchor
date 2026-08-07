import CoreAudio
import XCTest
@testable import XM5Latency

/// Hardware-free coverage for `LatencySweep`. Nothing below calls `.start()`
/// on any engine/source/capture, calls `LatencySweep.run(...)`, or otherwise
/// opens a CoreAudio device — the class-level tests below construct
/// `LatencySweep` itself (whose `init` performs no CoreAudio call at all,
/// only storing its arguments and calling the pure `Chirp.generate`), and
/// every other test targets a free function extracted specifically so it
/// could be exercised without hardware.
///
/// `LatencySweep.runOne`/`runTrial` orchestrate real IOProc-backed devices
/// end to end and are not covered here for that reason — see the task-8
/// report for why that residual seam is an accepted, disclosed gap rather
/// than a mocked-out substitute.
final class LatencySweepTests: XCTestCase {

    // MARK: - Fixtures

    private func device(id: AudioObjectID = 1,
                        name: String = "Test Device",
                        inputChannels: Int = 0,
                        outputChannels: Int = 2,
                        rate: Double = 44100,
                        unreadableProperties: [String] = []) -> AudioDeviceInfo {
        AudioDeviceInfo(
            id: id, uid: "test-uid-\(id)", name: name,
            inputChannels: inputChannels, outputChannels: outputChannels,
            nominalSampleRate: rate, availableSampleRates: [rate],
            latencyFrames: 0, safetyOffsetFrames: 0,
            streamLatencyFrames: 0, bufferFrameSize: 0,
            unreadableProperties: unreadableProperties
        )
    }

    // MARK: - computeLatencySeconds (deviation-3-adjacent: the central arithmetic)

    func testComputeLatencySecondsKnownGoodCase() {
        // Emit at tick 0, so `seconds(fromTicks: emitTicks)` is exactly 0
        // regardless of the machine's timebase ratio. Capture starts 50 ms
        // later; the correlation places its peak 100 frames further into
        // the capture — at 44100 Hz that is 100/44100 s. Hand-computed
        // expected value, independent of the function under test:
        //   elapsed = 0.05 + 100/44100
        //   latency = elapsed - inputPathSeconds(0.01) - acousticSeconds(0.0003)
        //           = 0.0419675736961... s
        let sampleRate = 44100.0
        let captureStartTicks = UInt64(HostTime.ticks(fromSeconds: 0.05).rounded())
        let expected = (0.05 + 100.0 / sampleRate) - 0.01 - 0.0003

        let latency = computeLatencySeconds(
            emitTicks: 0,
            captureStartTicks: captureStartTicks,
            peakOffsetFrames: 100,
            sampleRate: sampleRate,
            inputPathSeconds: 0.01,
            acousticSeconds: 0.0003)

        XCTAssertEqual(latency ?? -1, expected, accuracy: 1e-6)
    }

    func testComputeLatencySecondsRejectsNegativeResult() {
        // Emit "later" than the capture starts: elapsed is negative before
        // any subtraction. A negative result means the timing model is
        // wrong, not that audio arrived early, so it must be rejected.
        let emitTicks = UInt64(HostTime.ticks(fromSeconds: 1.0).rounded())
        let latency = computeLatencySeconds(
            emitTicks: emitTicks,
            captureStartTicks: 0,
            peakOffsetFrames: 0,
            sampleRate: 44100,
            inputPathSeconds: 0,
            acousticSeconds: 0)
        XCTAssertNil(latency)
    }

    func testComputeLatencySecondsRejectsExactZeroBoundary() {
        // emitTicks == captureStartTicks with a zero frame offset makes
        // `elapsed` exactly 0.0 — a bit-identical Double subtraction, no
        // floating-point rounding involved, since both sides call the same
        // pure conversion with the same UInt64 input. With inputPathSeconds
        // and acousticSeconds also zero, `latency` lands exactly on the
        // guard's boundary. The guard is `latency > 0`, not `>= 0`, so an
        // exact zero must still be rejected.
        let latency = computeLatencySeconds(
            emitTicks: 12_345_678,
            captureStartTicks: 12_345_678,
            peakOffsetFrames: 0,
            sampleRate: 44100,
            inputPathSeconds: 0,
            acousticSeconds: 0)
        XCTAssertNil(latency)
    }

    // MARK: - timingLooksValid

    func testTimingLooksValidTrueWhenBothNonzero() {
        XCTAssertTrue(timingLooksValid(emitTicks: 1, captureStartTicks: 1))
    }

    func testTimingLooksValidFalseWhenEmitTicksIsZero() {
        // 0 is ClickSource.emitHostTime's "nothing has fired yet" sentinel.
        XCTAssertFalse(timingLooksValid(emitTicks: 0, captureStartTicks: 42))
    }

    func testTimingLooksValidFalseWhenCaptureStartTicksIsZero() {
        // 0 is MicCapture.startHostTime's "no frame captured yet" sentinel.
        XCTAssertFalse(timingLooksValid(emitTicks: 42, captureStartTicks: 0))
    }

    func testTimingLooksValidFalseWhenBothZero() {
        XCTAssertFalse(timingLooksValid(emitTicks: 0, captureStartTicks: 0))
    }

    // MARK: - correlationIsAcceptable

    func testCorrelationIsAcceptableTrueAboveThreshold() {
        let correlation = CorrelationResult(peakOffsetFrames: 10, peakValue: 1, snr: 15)
        XCTAssertTrue(correlationIsAcceptable(correlation, threshold: 10))
    }

    func testCorrelationIsAcceptableTrueAtExactThreshold() {
        // The guard is `snr >= threshold`, so the boundary itself passes.
        let correlation = CorrelationResult(peakOffsetFrames: 10, peakValue: 1, snr: 10)
        XCTAssertTrue(correlationIsAcceptable(correlation, threshold: 10))
    }

    func testCorrelationIsAcceptableFalseBelowThreshold() {
        let correlation = CorrelationResult(peakOffsetFrames: 10, peakValue: 1, snr: 9.9)
        XCTAssertFalse(correlationIsAcceptable(correlation, threshold: 10))
    }

    func testCorrelationIsAcceptableFalseWhenNil() {
        // Covers crossCorrelate reporting the signal was too short to
        // contain the template at all.
        XCTAssertFalse(correlationIsAcceptable(nil, threshold: 10))
    }

    // MARK: - selectBuiltInMicrophoneCandidateIDs

    func testPrefersBuiltInOverGenericMicrophoneName() {
        // "Built-in" is tried before "Microphone", so a device matching the
        // higher-priority tier must be returned first even though a
        // lower-priority match also exists.
        let devices: [(id: AudioObjectID, name: String, inputChannels: Int)] = [
            (id: 1, name: "Some USB Microphone", inputChannels: 1),
            (id: 2, name: "MacBook Pro Built-in Microphone", inputChannels: 1),
        ]
        let ids = selectBuiltInMicrophoneCandidateIDs(from: devices, excludingNameContaining: "WF-1000XM5")
        XCTAssertEqual(ids.first, 2)
    }

    func testExcludesXM5EvenWhenNameContainsMicrophone() {
        // This is the whole point of the exclusion parameter: reading the
        // earbuds' own microphone would force the A2DP-to-HFP switch this
        // project exists to avoid, even though its name matches "Microphone".
        let devices: [(id: AudioObjectID, name: String, inputChannels: Int)] = [
            (id: 1, name: "WF-1000XM5 Microphone", inputChannels: 1),
        ]
        let ids = selectBuiltInMicrophoneCandidateIDs(from: devices, excludingNameContaining: "WF-1000XM5")
        XCTAssertTrue(ids.isEmpty)
    }

    func testSkipsDevicesWithZeroInputChannels() {
        // An output-only device that happens to have "Built-in" in its name
        // (e.g. "MacBook Pro Speakers") must not be selected as a microphone.
        let devices: [(id: AudioObjectID, name: String, inputChannels: Int)] = [
            (id: 1, name: "MacBook Pro Speakers", inputChannels: 0),
        ]
        let ids = selectBuiltInMicrophoneCandidateIDs(from: devices, excludingNameContaining: "WF-1000XM5")
        XCTAssertTrue(ids.isEmpty)
    }

    func testReturnsEmptyWhenNoCandidateMatches() {
        let devices: [(id: AudioObjectID, name: String, inputChannels: Int)] = [
            (id: 1, name: "BlackHole 2ch", inputChannels: 2),
        ]
        let ids = selectBuiltInMicrophoneCandidateIDs(from: devices, excludingNameContaining: "WF-1000XM5")
        XCTAssertTrue(ids.isEmpty)
    }

    func testFallsBackToLaterTierWhenEarlierTierAbsent() {
        // No "Built-in" or "MacBook" name present, only "Microphone" — the
        // third tier must still be found.
        let devices: [(id: AudioObjectID, name: String, inputChannels: Int)] = [
            (id: 7, name: "External USB Microphone", inputChannels: 1),
        ]
        let ids = selectBuiltInMicrophoneCandidateIDs(from: devices, excludingNameContaining: "WF-1000XM5")
        XCTAssertEqual(ids, [7])
    }

    // MARK: - LatencySweep.init (deviation 3: reject an untrustworthy input path)

    func testInitThrowsWhenMicrophoneHasUnreadableProperties() {
        // inputPathSeconds(microphone) sums four properties; if the HAL
        // refused to answer any of them, AudioDeviceInfo defaults it to 0 —
        // indistinguishable from a genuine zero unless unreadableProperties
        // is also checked. LatencySweep.init must refuse to run rather than
        // silently subtract a fabricated zero from every trial.
        let mic = device(id: 3, name: "Built-in Microphone", inputChannels: 1,
                         unreadableProperties: ["latency", "buffer"])
        XCTAssertThrowsError(try LatencySweep(
            blackHole: device(id: 1, name: "BlackHole 2ch", outputChannels: 2),
            output: device(id: 2, name: "WF-1000XM5", outputChannels: 2),
            microphone: mic)
        ) { error in
            guard case LatencySweepError.unreliableMicrophoneInputPath(let name, let unreadable) = error else {
                return XCTFail("expected .unreliableMicrophoneInputPath, got \(error)")
            }
            XCTAssertEqual(name, "Built-in Microphone")
            XCTAssertEqual(unreadable, ["latency", "buffer"])
        }
    }

    func testInitSucceedsWhenMicrophoneHasNoUnreadableProperties() {
        let mic = device(id: 3, name: "Built-in Microphone", inputChannels: 1)
        XCTAssertNoThrow(try LatencySweep(
            blackHole: device(id: 1, name: "BlackHole 2ch", outputChannels: 2),
            output: device(id: 2, name: "WF-1000XM5", outputChannels: 2),
            microphone: mic))
    }

    func testUnreliableMicrophoneInputPathErrorDescribesWhichPropertiesFailed() {
        let error = LatencySweepError.unreliableMicrophoneInputPath(
            name: "Built-in Microphone", unreadable: ["safety", "stream"])
        let description = error.description
        XCTAssertTrue(description.contains("Built-in Microphone"))
        XCTAssertTrue(description.contains("safety"))
        XCTAssertTrue(description.contains("stream"))
    }
}
