import CoreAudio
import XCTest
@testable import AnchorLatency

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

    func testComputeLatencySecondsWithANonzeroEmitAnchor() {
        // The three cases around this one all either leave `emitTicks` at 0 or
        // expect `nil`, so every one of them still passes if the emit anchor's
        // contribution is doubled or halved (Task 8 review, I6). Here the
        // anchor is nonzero and load-bearing, and the expected value is hand-
        // computed from the stated formula rather than from running the code:
        //   elapsed = 0.45 - 0.20 + 500/44100 = 0.2613378684807256
        //   latency = elapsed - 0.02 - 0.0003 = 0.2410378684807256
        let sampleRate = 44100.0
        let emitTicks = UInt64(HostTime.ticks(fromSeconds: 0.20).rounded())
        let captureStartTicks = UInt64(HostTime.ticks(fromSeconds: 0.45).rounded())
        let expected = (0.45 - 0.20 + 500.0 / sampleRate) - 0.02 - 0.0003

        let latency = computeLatencySeconds(
            emitTicks: emitTicks,
            captureStartTicks: captureStartTicks,
            peakOffsetFrames: 500,
            sampleRate: sampleRate,
            inputPathSeconds: 0.02,
            acousticSeconds: 0.0003)

        XCTAssertEqual(latency ?? -1, expected, accuracy: 1e-6)
        XCTAssertEqual(latency ?? -1, 0.2410378684807256, accuracy: 1e-6)

        // Pins the emit anchor's coefficient at exactly -1: doubling the
        // anchor must move the answer by exactly -0.20 s, which no scaling
        // error on that term can also satisfy.
        let doubledAnchor = computeLatencySeconds(
            emitTicks: emitTicks * 2,
            captureStartTicks: captureStartTicks,
            peakOffsetFrames: 500,
            sampleRate: sampleRate,
            inputPathSeconds: 0.02,
            acousticSeconds: 0.0003)
        XCTAssertEqual(doubledAnchor ?? -1, expected - 0.20, accuracy: 1e-6)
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

    // MARK: - selectBuiltInSpeakerCandidateIndex (Task 10 review, I6)

    func testPrefersBuiltInOverMacBookTierForSpeakers() {
        // "Built-in" is tried before "MacBook", so a tier-1 match must win
        // even when the tier-2 candidate appears earlier in the array.
        let devices: [(name: String, outputChannels: Int)] = [
            (name: "MacBook Pro Speakers", outputChannels: 2),
            (name: "Built-in Output", outputChannels: 2),
        ]
        let index = selectBuiltInSpeakerCandidateIndex(from: devices)
        XCTAssertEqual(index, 1)
    }

    func testAcceptsOutputSubstringAsWellAsSpeakerInTheName() {
        // The requirement is "speaker" OR "output" — "output" alone must
        // also satisfy it, not just "speaker".
        let devices: [(name: String, outputChannels: Int)] = [
            (name: "MacBook Pro Output", outputChannels: 2),
        ]
        XCTAssertEqual(selectBuiltInSpeakerCandidateIndex(from: devices), 0)
    }

    func testRejectsBuiltInNameWithoutSpeakerOrOutputSubstring() {
        // "Built-in" matches the tier-1 name substring, but nothing here
        // says "speaker" or "output", and nothing says "macbook" either —
        // this must fall through to nil rather than the fallback tier
        // rescuing it (the fallback only checks for "macbook").
        let devices: [(name: String, outputChannels: Int)] = [
            (name: "Built-in Whatever", outputChannels: 2),
        ]
        XCTAssertNil(selectBuiltInSpeakerCandidateIndex(from: devices))
    }

    func testSkipsZeroOutputChannelDevicesInTheNamedTiers() {
        // A device that otherwise matches tier 1 by name but carries no
        // actual output channel (e.g. a stale or disconnected entry) must
        // not be selected.
        let devices: [(name: String, outputChannels: Int)] = [
            (name: "MacBook Pro Speakers", outputChannels: 0),
        ]
        XCTAssertNil(selectBuiltInSpeakerCandidateIndex(from: devices))
    }

    func testFallsBackToMacbookOnlyTierWhenNoSpeakerOrOutputNameMatches() {
        // No device satisfies the "speaker"/"output" requirement of the
        // first two tiers, but one is still named for the machine and
        // carries output channels — the fallback tier must still find it.
        let devices: [(name: String, outputChannels: Int)] = [
            (name: "BlackHole 2ch", outputChannels: 2),
            (name: "MacBook Pro Microphone", outputChannels: 0),
            (name: "MacBook Pro", outputChannels: 2),
        ]
        XCTAssertEqual(selectBuiltInSpeakerCandidateIndex(from: devices), 2)
    }

    func testReturnsNilWhenNoSpeakerCandidateMatchesAtAll() {
        // Both devices carry output channels, but neither name says
        // "built-in" or "macbook" — output channels alone must never be
        // enough to select a device (this is the failure mode I6 exists to
        // guard against: silently measuring the wrong device).
        let devices: [(name: String, outputChannels: Int)] = [
            (name: "BlackHole 2ch", outputChannels: 2),
            (name: "WF-1000XM5", outputChannels: 2),
        ]
        XCTAssertNil(selectBuiltInSpeakerCandidateIndex(from: devices))
    }

    func testSpeakerMatchingIsCaseInsensitive() {
        let devices: [(name: String, outputChannels: Int)] = [
            (name: "built-in SPEAKERS", outputChannels: 2),
        ]
        XCTAssertEqual(selectBuiltInSpeakerCandidateIndex(from: devices), 0)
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

    // MARK: - The escape hatch and its remediation text (Task 8 review, I7)

    func testInitSucceedsWithUnreadablePropertiesWhenTheEscapeHatchIsSet() {
        // Refusing to run is the right default, but an operator who has
        // checked the machine and still wants a figure must not be stuck with
        // no way through. Rows measured this way are marked untrusted.
        let mic = device(id: 3, name: "Built-in Microphone", inputChannels: 1,
                         unreadableProperties: ["latency"])
        XCTAssertNoThrow(try LatencySweep(
            blackHole: device(id: 1, name: "BlackHole 2ch", outputChannels: 2),
            output: device(id: 2, name: "WF-1000XM5", outputChannels: 2),
            microphone: mic,
            allowUnreadableInputPath: true))
    }

    func testUnreliableMicrophoneInputPathErrorTellsTheOperatorWhatToDo() {
        // The likeliest real cause is a TCC microphone-permission denial for
        // the terminal, which the operator cannot guess from "properties could
        // not be read". The message must name it and name the escape hatch.
        let description = LatencySweepError.unreliableMicrophoneInputPath(
            name: "Built-in Microphone", unreadable: ["latency"]).description
        XCTAssertTrue(description.contains("Privacy & Security"))
        XCTAssertTrue(description.contains("Microphone"))
        XCTAssertTrue(description.contains("--allow-unreadable-input-path"))
    }

    func testMicrophoneVanishedAfterStartErrorIsDistinctFromAnUnreadableOne() {
        let description = LatencySweepError.microphoneVanishedAfterStart(
            name: "Built-in Microphone").description
        XCTAssertTrue(description.contains("Built-in Microphone"))
        // No escape hatch is offered here: there is no partial reading to
        // weigh, the device simply is not answering.
        XCTAssertFalse(description.contains("--allow-unreadable-input-path"))
    }

    // MARK: - verifiedMicrophoneSnapshot (Task 8 review, I3)

    func testVerifiedMicrophoneSnapshotReturnsTheLiveSnapshot() throws {
        // The snapshot taken at `measure` startup is stale by the time capture
        // is live: MicCapture.init may have moved the device to 44100 Hz and
        // starting IO settles the buffer size and stream latency that
        // inputPathSeconds sums. The live one must win.
        let live = device(id: 3, name: "Built-in Microphone", inputChannels: 1)
        let resolved = try verifiedMicrophoneSnapshot(live, fallbackName: "Built-in Microphone",
                                                      allowUnreadable: false)
        XCTAssertEqual(resolved.id, 3)
    }

    func testVerifiedMicrophoneSnapshotThrowsWhenTheLiveSnapshotIsUnreadable() {
        // A device whose properties read cleanly before its capture stream
        // started can stop answering once it is live; the guard has to apply
        // to the snapshot actually used for the arithmetic, not only to the
        // one checked in init.
        let live = device(id: 3, name: "Built-in Microphone", inputChannels: 1,
                          unreadableProperties: ["stream"])
        XCTAssertThrowsError(try verifiedMicrophoneSnapshot(
            live, fallbackName: "Built-in Microphone", allowUnreadable: false)
        ) { error in
            guard case LatencySweepError.unreliableMicrophoneInputPath(_, let unreadable) = error else {
                return XCTFail("expected .unreliableMicrophoneInputPath, got \(error)")
            }
            XCTAssertEqual(unreadable, ["stream"])
        }
    }

    func testVerifiedMicrophoneSnapshotHonoursTheEscapeHatch() throws {
        let live = device(id: 3, name: "Built-in Microphone", inputChannels: 1,
                          unreadableProperties: ["stream"])
        let resolved = try verifiedMicrophoneSnapshot(live, fallbackName: "Built-in Microphone",
                                                      allowUnreadable: true)
        XCTAssertEqual(resolved.unreadableProperties, ["stream"])
    }

    func testVerifiedMicrophoneSnapshotThrowsWhenTheDeviceCannotBeDescribed() {
        // Not the same failure as "some properties unreadable", and the escape
        // hatch must not rescue it — there is nothing to fall back to.
        XCTAssertThrowsError(try verifiedMicrophoneSnapshot(
            nil, fallbackName: "Built-in Microphone", allowUnreadable: true)
        ) { error in
            guard case LatencySweepError.microphoneVanishedAfterStart(let name) = error else {
                return XCTFail("expected .microphoneVanishedAfterStart, got \(error)")
            }
            XCTAssertEqual(name, "Built-in Microphone")
        }
    }

    // MARK: - requiredConsensusTrials

    func testRequiredConsensusTrialsRoundsUp() {
        XCTAssertEqual(requiredConsensusTrials(validTrials: 7, fraction: 0.8), 6)
        XCTAssertEqual(requiredConsensusTrials(validTrials: 10, fraction: 0.8), 8)
        XCTAssertEqual(requiredConsensusTrials(validTrials: 20, fraction: 0.8), 16)
        XCTAssertEqual(requiredConsensusTrials(validTrials: 3, fraction: 0.8), 3)
    }

    func testRequiredConsensusTrialsNeverDropsBelowOne() {
        // A single-trial sample still has to agree with itself; 0 would make
        // the gate vacuous for tiny samples.
        XCTAssertEqual(requiredConsensusTrials(validTrials: 1, fraction: 0.8), 1)
        XCTAssertEqual(requiredConsensusTrials(validTrials: 0, fraction: 0.8), 0)
    }

    // MARK: - The dispersion gate (Task 8 review, C1)
    //
    // Both cases below are real data from the first hardware sweep, and they
    // pull in opposite directions: one must be rejected even though the
    // outliers hold the centre, the other must be published even though one
    // outlier blows the spread wide open.

    func testDispersionGateRejectsBufferSixtyFourWhereTheOutliersAreTheMajority() {
        // buffer 64: 706.6 ms (snr 24.8), 679.0 ms (snr 14.5), 290.0 ms (snr
        // 32.0). Both outliers cleared the 10.0 SNR bar comfortably — they are
        // confident correlations onto the XM5's own jitter-buffer re-priming,
        // not weak ones — so no per-trial gate can catch them.
        let sample = [0.7066, 0.6790, 0.2900]

        // The trap this gate had to survive: the WRONG answer captured the
        // centre. The median is 679.0 ms and the deviation about it is 27.6 ms
        // — 4% — so a median-absolute-deviation gate would call this sample
        // tight and publish a figure wrong by more than 2x.
        XCTAssertEqual(statistics(sample)!.median, 0.6790, accuracy: 1e-9)
        XCTAssertEqual(abs(0.7066 - 0.6790) / 0.6790, 0.0407, accuracy: 0.001)

        // minimumValidTrials is lowered to 3 here on purpose, so the attempt
        // floor cannot mask the agreement gate: even if three trials were
        // enough to qualify, these three must not publish.
        let verdict = reliabilityVerdict(latencies: sample, attemptedTrials: 3,
                                         minimumValidTrials: 3)
        guard case .trialsDisagree(let consensus, let valid, let required, _) = verdict else {
            return XCTFail("expected .trialsDisagree, got \(verdict)")
        }
        XCTAssertEqual(consensus, 2)
        XCTAssertEqual(valid, 3)
        XCTAssertEqual(required, 3)
    }

    func testDispersionGateStillPublishesNineGoodTrialsPlusOneOutlier() {
        // Nine trials near 290 ms and one near 900. A gate on raw spread fails
        // this case: the single outlier pushes max - min past 200% of the
        // median, which would discard a result nine independent trials agree
        // on. This is the constraint that rules out every whole-sample spread
        // statistic.
        let sample = [0.2895, 0.2900, 0.2904, 0.2912, 0.2898,
                      0.2906, 0.2921, 0.2889, 0.2903, 0.9000]
        let stats = statistics(sample)!
        XCTAssertGreaterThan((stats.maximum - stats.minimum) / stats.median, 2.0)

        let verdict = reliabilityVerdict(latencies: sample, attemptedTrials: 10)
        guard case .reliable(let consensus, let valid) = verdict else {
            return XCTFail("expected .reliable, got \(verdict)")
        }
        XCTAssertEqual(consensus, 9)
        XCTAssertEqual(valid, 10)
        // And the published headline is the right one, not the outlier's.
        XCTAssertEqual(stats.median * 1000, 290.35, accuracy: 0.5)
    }

    func testDispersionGateRejectsTheBufferSixtyFourPatternAtTheDefaultTrialCount() {
        // C1's actual scenario: the observed 2-of-3 outlier rate carried onto
        // the default --trials 10. Every trial survives rejection, so the old
        // survival-only gate reported `reliable: true` with a median of 679 ms
        // — a figure wrong by more than 2x with nothing flagging it.
        let sample = [0.7066, 0.6790, 0.2900, 0.7066, 0.6790,
                      0.2900, 0.7066, 0.6790, 0.2900, 0.7066]
        XCTAssertEqual(sample.count, 10, "all ten survive rejection — survival is not agreement")
        XCTAssertEqual(statistics(sample)!.median, 0.6790, accuracy: 1e-9)

        let verdict = reliabilityVerdict(latencies: sample, attemptedTrials: 10)
        guard case .trialsDisagree(let consensus, _, let required, _) = verdict else {
            return XCTFail("expected .trialsDisagree, got \(verdict)")
        }
        XCTAssertEqual(consensus, 7)
        XCTAssertEqual(required, 8)
    }

    func testDispersionGatePublishesATightTenTrialRun() {
        // The gate must not be so strict that a genuinely good run cannot get
        // through. These are buffer 128's real figures with plausible jitter.
        let sample = [0.2917, 0.2917, 0.2916, 0.2921, 0.2913,
                      0.2919, 0.2915, 0.2918, 0.2920, 0.2914]
        let verdict = reliabilityVerdict(latencies: sample, attemptedTrials: 10)
        XCTAssertEqual(verdict, .reliable(consensusTrials: 10, validTrials: 10))
    }

    // MARK: - Trials below the reliability floor (Task 8 review, D1)

    func testTooFewTrialsAttemptedIsDistinctFromTooManyRejected() {
        // `--trials 3` made reliability unsatisfiable by construction, and the
        // old wording printed the result as `UNRELIABLE — only 3/3 trials
        // valid`: a 100% success rate reported as a failure. The two causes
        // must be separable by the operator.
        let clean = [0.2900, 0.2910, 0.2905]
        XCTAssertEqual(reliabilityVerdict(latencies: clean, attemptedTrials: 3),
                       .tooFewTrialsAttempted(valid: 3, attempted: 3, required: 7))
        XCTAssertEqual(reliabilityVerdict(latencies: clean, attemptedTrials: 10),
                       .tooManyTrialsRejected(valid: 3, attempted: 10, required: 7))
    }

    func testTooFewTrialsAttemptedIsCheckedBeforeAgreement() {
        // Even a sample that would also fail the agreement gate must report
        // the attempt floor first: the operator's fix is different (raise
        // --trials, not improve the setup).
        let scattered = [0.7066, 0.6790, 0.2900]
        XCTAssertEqual(reliabilityVerdict(latencies: scattered, attemptedTrials: 3),
                       .tooFewTrialsAttempted(valid: 3, attempted: 3, required: 7))
    }

    func testTooFewTrialsAttemptedMessageDoesNotReadAsARejection() {
        let text = ReliabilityVerdict
            .tooFewTrialsAttempted(valid: 3, attempted: 3, required: 7).description
        XCTAssertTrue(text.contains("is not a rejection"))
        XCTAssertTrue(text.contains("--trials 7"))
    }

    func testTrialsDisagreeMessageExplainsThatSurvivalIsNotAgreement() {
        let text = ReliabilityVerdict
            .trialsDisagree(consensusTrials: 7, validTrials: 10,
                            requiredConsensus: 8, relativeTolerance: 0.1).description
        XCTAssertTrue(text.contains("NOT PUBLISHED"))
        XCTAssertTrue(text.contains("Survival is not agreement"))
        XCTAssertTrue(text.contains("10%"))
    }

    // MARK: - BufferSizeResult (Task 8 review, M2 and I5)

    func testResultWithNoEngineReportsNoSafetyReadingRatherThanZero() {
        // The catch path used to hardcode `safetyViolations: 0,
        // safetyTrapOverflowed: false`, which is byte-for-byte what a
        // genuinely clean run looks like. Once the RT count prints on every
        // branch, that fabrication would be printed as if measured.
        let result = BufferSizeResult(
            bufferFrames: 64, actualOutputBufferFrames: nil, actualInputBufferFrames: nil,
            outputDeviceName: "WF-1000XM5", inputDeviceName: "BlackHole 2ch",
            statistics: nil, validTrials: 0, attemptedTrials: 10,
            verdict: reliabilityVerdict(latencies: [], attemptedTrials: 10),
            engine: nil, inputPathTrusted: true, inputPathMicrophone: nil)
        XCTAssertNil(result.safetyViolations)
        XCTAssertNil(result.safetyTrapOverflowed)
        XCTAssertFalse(result.reliable)
        XCTAssertNil(result.inputPathMicrophone)
    }

    func testResultCarriesTheEngineCountersThatDiagnoseAScatteredRun() {
        // overruns/underruns/ring fill were collected and thrown away; they
        // are what would explain a trial that correlated confidently onto
        // something other than the direct arrival.
        let stats = PassthroughStats(overruns: 3, underruns: 5, framesIn: 100, framesOut: 90,
                                     procCalls: 10, meanProcSeconds: 0.001,
                                     maxProcSeconds: 0.002, ringFillFrames: 512)
        let result = BufferSizeResult(
            bufferFrames: 64, actualOutputBufferFrames: 64, actualInputBufferFrames: 64,
            outputDeviceName: "WF-1000XM5", inputDeviceName: "BlackHole 2ch",
            statistics: statistics([0.29, 0.29]), validTrials: 2, attemptedTrials: 10,
            verdict: reliabilityVerdict(latencies: [0.29, 0.29], attemptedTrials: 10),
            engine: EngineReading(safetyViolations: 2, safetyTrapOverflowed: true, stats: stats),
            inputPathTrusted: true, inputPathMicrophone: nil)
        XCTAssertEqual(result.engine?.stats.overruns, 3)
        XCTAssertEqual(result.engine?.stats.underruns, 5)
        XCTAssertEqual(result.engine?.stats.ringFillFrames, 512)
        XCTAssertEqual(result.safetyViolations, 2)
        XCTAssertEqual(result.safetyTrapOverflowed, true)
    }

    func testReliableIsDerivedFromTheVerdictAndCannotDisagreeWithIt() {
        let result = BufferSizeResult(
            bufferFrames: 128, actualOutputBufferFrames: 128, actualInputBufferFrames: 128,
            outputDeviceName: "WF-1000XM5", inputDeviceName: "BlackHole 2ch",
            statistics: statistics([0.29]), validTrials: 1, attemptedTrials: 1,
            verdict: .reliable(consensusTrials: 1, validTrials: 1),
            engine: nil, inputPathTrusted: true, inputPathMicrophone: nil)
        XCTAssertTrue(result.reliable)
    }

    func testResultCarriesTheLiveMicrophoneUsedForItsInputPathCorrection() {
        // A caller (runSelfTest, Task 10 review I1) needs this to print what
        // was actually subtracted from every trial in the row — the median
        // alone gives no way to check the correction's sign or magnitude.
        let mic = device(id: 9, name: "MacBook Pro Microphone", inputChannels: 1)
        let result = BufferSizeResult(
            bufferFrames: 256, actualOutputBufferFrames: 256, actualInputBufferFrames: 256,
            outputDeviceName: "MacBook Pro Speakers", inputDeviceName: "BlackHole 2ch",
            statistics: statistics([0.02]), validTrials: 1, attemptedTrials: 1,
            verdict: .reliable(consensusTrials: 1, validTrials: 1),
            engine: nil, inputPathTrusted: true, inputPathMicrophone: mic)
        XCTAssertEqual(result.inputPathMicrophone?.id, 9)
        XCTAssertEqual(result.inputPathMicrophone?.name, "MacBook Pro Microphone")
    }

    // MARK: - evaluateSelfTest (Task 10; human-partner ruling: pass requires
    // BOTH the ceiling AND trial agreement, not the ceiling alone)

    func testEvaluateSelfTestPassesWhenUnderCeilingAndTrialsAgree() {
        let stats = statistics([0.020, 0.021, 0.019, 0.020, 0.021,
                                0.020, 0.019])!
        let verdict = ReliabilityVerdict.reliable(consensusTrials: 7, validTrials: 7)

        let result = evaluateSelfTest(stats, verdict: verdict)

        XCTAssertTrue(result.passed)
        XCTAssertTrue(result.ceilingCleared)
        XCTAssertTrue(result.trialsAgree)
    }

    func testEvaluateSelfTestFailsOnCeilingAloneWhenTrialsStillAgree() {
        // 340 ms median, but the trials agree with each other — the ceiling
        // is the only broken condition, and the result must say so, not just
        // report a bare failure.
        let stats = statistics([0.340, 0.341, 0.339, 0.340, 0.341,
                                0.340, 0.339])!
        let verdict = ReliabilityVerdict.reliable(consensusTrials: 7, validTrials: 7)

        let result = evaluateSelfTest(stats, verdict: verdict)

        XCTAssertFalse(result.passed)
        XCTAssertFalse(result.ceilingCleared, "the 340 ms median must be the reason this fails")
        XCTAssertTrue(result.trialsAgree, "trial agreement is not the broken condition here")
    }

    func testEvaluateSelfTestFailsOnDisagreementAloneWhenMedianIsUnderCeiling() {
        // Median comfortably under the ceiling, but the trials do not agree
        // with each other — exactly the data Task 8's reliability gate exists
        // to reject, and the brief's original `passed = median < ceiling`
        // would have printed PASS on it. Chosen so the median itself clears
        // the ceiling on its own, isolating disagreement as the sole broken
        // condition.
        let stats = statistics([0.020, 0.021, 0.090])!
        let verdict = ReliabilityVerdict.trialsDisagree(
            consensusTrials: 2, validTrials: 3, requiredConsensus: 3, relativeTolerance: 0.10)

        let result = evaluateSelfTest(stats, verdict: verdict)

        XCTAssertFalse(result.passed)
        XCTAssertTrue(result.ceilingCleared, "the median is under the ceiling; that is not the failure")
        XCTAssertFalse(result.trialsAgree, "trial disagreement must be the reason this fails")
    }

    func testEvaluateSelfTestFailsOnNilStatistics() {
        let verdict = ReliabilityVerdict.tooManyTrialsRejected(valid: 2, attempted: 10, required: 7)

        let result = evaluateSelfTest(nil, verdict: verdict)

        XCTAssertFalse(result.passed)
        XCTAssertFalse(result.ceilingCleared, "there is no median to clear the ceiling")
        XCTAssertFalse(result.trialsAgree)
        XCTAssertNil(result.statistics)
    }

    func testEvaluateSelfTestFailsOnZeroOrNegativeMedian() {
        // computeLatencySeconds already rejects <= 0 results before they
        // reach statistics(_:), but evaluateSelfTest must not treat a
        // pathological zero/negative median as clearing the ceiling merely
        // because it is numerically less than it.
        let zero = Statistics(median: 0, minimum: 0, maximum: 0,
                              standardDeviation: 0, sampleCount: 7)
        let negative = Statistics(median: -0.01, minimum: -0.02, maximum: 0,
                                  standardDeviation: 0.005, sampleCount: 7)
        let verdict = ReliabilityVerdict.reliable(consensusTrials: 7, validTrials: 7)

        let zeroResult = evaluateSelfTest(zero, verdict: verdict)
        XCTAssertFalse(zeroResult.passed)
        XCTAssertFalse(zeroResult.ceilingCleared)

        let negativeResult = evaluateSelfTest(negative, verdict: verdict)
        XCTAssertFalse(negativeResult.passed)
        XCTAssertFalse(negativeResult.ceilingCleared)
    }

    func testEvaluateSelfTestHonoursACustomCeiling() {
        let stats = statistics([0.070, 0.071, 0.069, 0.070, 0.071, 0.070, 0.069])!
        let verdict = ReliabilityVerdict.reliable(consensusTrials: 7, validTrials: 7)

        // Default 60 ms ceiling rejects a ~70 ms median...
        let defaultResult = evaluateSelfTest(stats, verdict: verdict)
        XCTAssertFalse(defaultResult.ceilingCleared)
        XCTAssertEqual(defaultResult.ceilingSeconds, 0.060)

        // ...but a wider ceiling passed in explicitly accepts it.
        let widerResult = evaluateSelfTest(stats, verdict: verdict, ceilingSeconds: 0.100)
        XCTAssertTrue(widerResult.ceilingCleared)
        XCTAssertTrue(widerResult.passed)
        XCTAssertEqual(widerResult.ceilingSeconds, 0.100)
    }

    func testEvaluateSelfTestCarriesTheVerdictThroughForOperatorFacingText() {
        // The result must surface the verdict itself, not just a pass/fail
        // bit, so a caller can print `verdict.description` — already written
        // for operators — rather than re-deriving its own explanation.
        let verdict = ReliabilityVerdict.trialsDisagree(
            consensusTrials: 2, validTrials: 3, requiredConsensus: 3, relativeTolerance: 0.10)
        let result = evaluateSelfTest(statistics([0.02, 0.021, 0.09]), verdict: verdict)
        XCTAssertEqual(result.verdict, verdict)
        XCTAssertTrue(result.verdict.description.contains("Survival is not agreement"))
    }
}
