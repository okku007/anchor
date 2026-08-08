import XCTest
@testable import XM5Latency

final class ReportTests: XCTestCase {

    // MARK: - Fixtures

    private func device(name: String = "Test Buds",
                        rates: [Double] = [44100, 48000],
                        nominal: Double = 44100,
                        latency: UInt32 = 100, safety: UInt32 = 20,
                        stream: UInt32 = 5, buffer: UInt32 = 256,
                        unreadable: [String] = []) -> AudioDeviceInfo {
        AudioDeviceInfo(
            id: 1, uid: "uid", name: name,
            inputChannels: 0, outputChannels: 2,
            nominalSampleRate: nominal, availableSampleRates: rates,
            latencyFrames: latency, safetyOffsetFrames: safety,
            streamLatencyFrames: stream, bufferFrameSize: buffer,
            unreadableProperties: unreadable)
    }

    private func engine(violations: UInt32 = 0, overflowed: Bool = false) -> EngineReading {
        EngineReading(
            safetyViolations: violations,
            safetyTrapOverflowed: overflowed,
            stats: PassthroughStats(overruns: 0, underruns: 0,
                                    framesIn: 0, framesOut: 0, procCalls: 1,
                                    meanProcSeconds: 0.00002, maxProcSeconds: 0.00009,
                                    ringFillFrames: 0))
    }

    // Parameter order below is `verdict` last among the scalar arguments
    // (rather than the brief's original position right after `median`)
    // because Swift requires labelled arguments to appear in the same
    // relative order as the declaration, and several call sites below pass
    // `verdict:` after `valid:`/`attempted:`/`trusted:`. Reordering the
    // declaration is the only change here — every default value and every
    // call site is exactly as specified.
    private func row(buffer: UInt32 = 256,
                     actualOut: UInt32? = 256, actualIn: UInt32? = 256,
                     median: Double? = 0.18,
                     valid: Int = 10, attempted: Int = 10,
                     trusted: Bool = true,
                     verdict: ReliabilityVerdict = .reliable(consensusTrials: 10, validTrials: 10),
                     engine: EngineReading? = nil,
                     liveMic: AudioDeviceInfo? = nil) -> BufferSizeResult {
        BufferSizeResult(
            bufferFrames: buffer,
            actualOutputBufferFrames: actualOut,
            actualInputBufferFrames: actualIn,
            outputDeviceName: "Test Buds", inputDeviceName: "BlackHole 2ch",
            statistics: median.map {
                Statistics(median: $0, minimum: $0 - 0.01, maximum: $0 + 0.01,
                           standardDeviation: 0.008, sampleCount: valid)
            },
            validTrials: valid, attemptedTrials: attempted,
            verdict: verdict,
            engine: engine ?? self.engine(),
            inputPathTrusted: trusted,
            inputPathMicrophone: liveMic ?? device(name: "MacBook Pro Microphone"))
    }

    private func soak(buffer: UInt32 = 256,
                      drift: Double? = 42, load: Double? = 0.4,
                      violations: UInt32 = 0, overflowed: Bool = false) -> SoakResult {
        SoakResult(bufferFrames: buffer,
                   actualOutputBufferFrames: buffer, actualInputBufferFrames: buffer,
                   seconds: 60, overruns: 0, underruns: 0,
                   driftPPM: drift,
                   meanProcSeconds: 0.00002, maxProcSeconds: 0.00009,
                   procLoadPercent: load,
                   safetyViolations: violations, safetyTrapOverflowed: overflowed)
    }

    private func passingSelfTest() -> SelfTestResult {
        evaluateSelfTest(Statistics(median: 0.030, minimum: 0.029, maximum: 0.031,
                                    standardDeviation: 0.001, sampleCount: 10),
                         verdict: .reliable(consensusTrials: 10, validTrials: 10))
    }

    private func input(sweep: [BufferSizeResult],
                       soaks: [SoakResult],
                       selfTest: SelfTestResult? = nil,
                       output: AudioDeviceInfo? = nil,
                       sampleRate: Double = 44100) -> ReportInput {
        let dev = output ?? device()
        return ReportInput(generatedAt: "2026-08-08",
                           outputDevice: dev, inputDevice: device(name: "BlackHole 2ch"),
                           microphone: device(name: "MacBook Pro Microphone"),
                           sweep: sweep, soaks: soaks,
                           selfTest: selfTest ?? passingSelfTest(),
                           sampleRate: sampleRate)
    }

    // MARK: - Verdict bands

    func testVerdictBands() {
        XCTAssertEqual(verdict(medianSeconds: 0.080), .good)
        XCTAssertEqual(verdict(medianSeconds: 0.150), .workable)
        XCTAssertEqual(verdict(medianSeconds: 0.220), .marginal)
        XCTAssertEqual(verdict(medianSeconds: 0.300), .notViable)
    }

    func testVerdictBoundariesAreInclusiveAtTheLowerEdge() {
        // 120 ms exactly belongs to "workable", not "good".
        XCTAssertEqual(verdict(medianSeconds: 0.1199), .good)
        XCTAssertEqual(verdict(medianSeconds: 0.120), .workable)
        XCTAssertEqual(verdict(medianSeconds: 0.200), .marginal)
        XCTAssertEqual(verdict(medianSeconds: 0.250), .notViable)
    }

    // MARK: - Verdict gating (human-partner ruling)

    func testNoBlockersOnACleanRun() {
        XCTAssertTrue(verdictBlockers(sweep: [row()], soaks: [soak()],
                                      selfTest: passingSelfTest()).isEmpty)
    }

    func testFailedSelfTestBlocksTheVerdict() {
        // Median well over the 60 ms ceiling; trials agree, so this pins the
        // ceiling condition alone.
        let failed = evaluateSelfTest(
            Statistics(median: 0.340, minimum: 0.33, maximum: 0.35,
                       standardDeviation: 0.005, sampleCount: 10),
            verdict: .reliable(consensusTrials: 10, validTrials: 10))
        XCTAssertFalse(failed.passed)

        let blockers = verdictBlockers(sweep: [row()], soaks: [soak()], selfTest: failed)
        XCTAssertEqual(blockers, [.selfTestFailed])

        let markdown = renderReport(input(sweep: [row()], soaks: [soak()], selfTest: failed))
        XCTAssertTrue(markdown.contains("No verdict"))
        // The measurements must survive the refusal.
        XCTAssertTrue(markdown.contains("180.0"))
        // …and the band must NOT be published.
        XCTAssertFalse(markdown.contains(Verdict.workable.summary))
    }

    func testUntrustedPublishedRowBlocksTheVerdict() {
        let blockers = verdictBlockers(sweep: [row(trusted: false)], soaks: [soak()],
                                       selfTest: passingSelfTest())
        XCTAssertEqual(blockers, [.inputPathUntrusted(bufferFrames: [256])])
    }

    func testUntrustedRowThatIsNotPublishedDoesNotBlockTheVerdict() {
        // An unreliable row never enters the verdict, so its trust state
        // cannot corrupt one.
        let unpublished = row(median: nil, trusted: false,
                              verdict: .tooManyTrialsRejected(valid: 2, attempted: 10, required: 7))
        let blockers = verdictBlockers(sweep: [unpublished, row()], soaks: [soak()],
                                       selfTest: passingSelfTest())
        XCTAssertTrue(blockers.isEmpty)
    }

    func testOverflowedSafetyTrapBlocksTheVerdict() {
        let blockers = verdictBlockers(sweep: [row()], soaks: [soak(overflowed: true)],
                                       selfTest: passingSelfTest())
        XCTAssertEqual(blockers, [.safetyTrapOverflowed(bufferFrames: [256])])
    }

    func testOverflowInTheSweepRowBlocksTheVerdictToo() {
        // The latch can trip during the sweep even when no soak ran.
        let tripped = row(engine: engine(overflowed: true))
        XCTAssertEqual(verdictBlockers(sweep: [tripped], soaks: [], selfTest: passingSelfTest()),
                       [.safetyTrapOverflowed(bufferFrames: [256])])
    }

    func testEveryBlockerIsNamedNotJustTheFirst() {
        let failed = evaluateSelfTest(nil, verdict: .tooManyTrialsRejected(
            valid: 0, attempted: 10, required: 7))
        let blockers = verdictBlockers(sweep: [row(trusted: false)],
                                       soaks: [soak(overflowed: true)],
                                       selfTest: failed)
        XCTAssertEqual(blockers.count, 3)
        let markdown = renderReport(input(sweep: [row(trusted: false)],
                                          soaks: [soak(overflowed: true)],
                                          selfTest: failed))
        for blocker in blockers {
            XCTAssertTrue(markdown.contains(blocker.description),
                          "report must name every blocker, missing: \(blocker)")
        }
    }

    // MARK: - Rendering

    func testRenderedReportContainsEverySpecRequiredSection() {
        let markdown = renderReport(input(sweep: [row()], soaks: [soak()]))

        XCTAssertTrue(markdown.contains("Rig self-test"))
        XCTAssertTrue(markdown.contains("Supported sample rates"))
        XCTAssertTrue(markdown.contains("CoreAudio self-reported"))
        XCTAssertTrue(markdown.contains("ppm"))
        XCTAssertTrue(markdown.contains("Assumptions"))
        XCTAssertTrue(markdown.contains("Real-time safety"))
        XCTAssertTrue(markdown.contains("Verdict"))
        XCTAssertTrue(markdown.contains("180.0"), "median must appear in ms")
        XCTAssertTrue(markdown.contains("44100 Hz"), "the rate actually run must appear")
    }

    func testUnpublishedRowIsExplainedWithItsOwnVerdictRatherThanGivenAFigure() {
        let rejected = row(buffer: 64, median: nil, valid: 2,
                           verdict: .tooManyTrialsRejected(valid: 2, attempted: 10, required: 7))
        let markdown = renderReport(input(sweep: [rejected], soaks: []))

        XCTAssertTrue(markdown.contains("not published"))
        // The operator-facing explanation itself, not a generic word.
        XCTAssertTrue(markdown.contains(rejected.verdict.description))
    }

    func testAShortSmokeRunIsNotReportedAsAMeasurementFailure() {
        // Task 8 D1: 3/3 valid trials is a 100% success rate, not a failure.
        let smoke = row(median: nil, valid: 3, attempted: 3,
                        verdict: .tooFewTrialsAttempted(valid: 3, attempted: 3, required: 7))
        let markdown = renderReport(input(sweep: [smoke], soaks: []))
        XCTAssertTrue(markdown.contains(smoke.verdict.description))
    }

    func testClampedBufferSizeIsSurfacedRatherThanTakenFromTheLabel() {
        // Requested 64, the HAL actually ran 512: the row's own label lies.
        let clamped = row(buffer: 64, actualOut: 512, actualIn: 64)
        let markdown = renderReport(input(sweep: [clamped], soaks: []))
        XCTAssertTrue(markdown.contains("512"))
        XCTAssertTrue(markdown.lowercased().contains("actually"))
    }

    func testReportStatesTheCorrectionTheTrialsActuallySubtracted() {
        // The pre-run snapshot says 381 frames; the live one the trials used
        // says 481. The report must state the live figure and flag the gap.
        let live = device(name: "MacBook Pro Microphone", latency: 200)
        let markdown = renderReport(input(sweep: [row(liveMic: live)], soaks: []))

        XCTAssertTrue(markdown.contains(ms(inputPathSeconds(live))),
                      "the correction actually subtracted must appear")
        XCTAssertTrue(markdown.contains("differs from"),
                      "a divergence between the pre-run and live snapshot must be flagged")
    }

    func testRowsThatSubtractedDifferentCorrectionsAreFlagged() {
        let a = row(buffer: 128, liveMic: device(name: "Mic", latency: 100))
        let b = row(buffer: 256, liveMic: device(name: "Mic", latency: 200))
        let markdown = renderReport(input(sweep: [a, b], soaks: []))
        XCTAssertTrue(markdown.contains("did not all subtract the same correction"))
    }

    func testNilDriftAndLoadAreNotPrintedAsZero() {
        let markdown = renderReport(input(sweep: [row()],
                                          soaks: [soak(drift: nil, load: nil)]))
        XCTAssertTrue(markdown.contains("not measured"))
        XCTAssertFalse(markdown.contains("+0.0 ppm"),
                       "a missing fit must never render as a measured zero")
    }

    func testOverflowedTrapIsNotReportedAsACleanRealTimeResult() {
        let markdown = renderReport(input(sweep: [row()], soaks: [soak(overflowed: true)]))
        XCTAssertTrue(markdown.contains("UNDERCOUNT"))
        XCTAssertFalse(markdown.contains("Zero allocations detected"),
                       "an overflowed latch means we stopped counting, not that we were clean")
    }

    func testNonZeroViolationsTriggerTheSpecReversalLanguage() {
        let markdown = renderReport(input(sweep: [row()], soaks: [soak(violations: 7)]))
        XCTAssertTrue(markdown.contains("§2.3"))
        XCTAssertFalse(markdown.contains("Zero allocations detected"))
    }

    // MARK: - Sample-rate reporting (Directive A)

    func testRateUnavailableOnTheOutputDeviceWarnsAboutTheMeasurementItself() {
        // The run used 44100 but the device does not offer it: a converter
        // sat inside the measured path.
        let odd = device(rates: [16000, 48000])
        let markdown = renderReport(input(sweep: [row()], soaks: [], output: odd))
        XCTAssertTrue(markdown.contains("converter"))
    }

    func testMissing48kIsReportedForStage1EvenWhenTheRunItselfWasClean() {
        // The real XM5: 44100 is native, so the measurement is sound, but
        // 48000 is absent and BUILD_SPEC §5's HRIR assumption breaks.
        let xm5 = device(rates: [16000, 44100])
        let markdown = renderReport(input(sweep: [row()], soaks: [], output: xm5))
        XCTAssertTrue(markdown.contains("SADIE"))
        XCTAssertFalse(markdown.contains("converter"),
                       "44100 is native here — the measurement path is clean")
    }

    // MARK: - Writing

    func testWriteReportCreatesMissingDirectories() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xm5-report-\(UUID().uuidString)")
        let path = dir.appendingPathComponent("nested/latency.md").path
        defer { try? FileManager.default.removeItem(at: dir) }

        try writeReport("# hello\n", to: path)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "# hello\n")
    }
}
