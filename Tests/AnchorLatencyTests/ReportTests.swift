import XCTest
@testable import AnchorLatency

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

    /// Isolates the text between `## <header>` and the next `## ` heading (or
    /// the end of the document), so an assertion can pin a specific table's
    /// cell rather than being satisfied by unrelated prose elsewhere in the
    /// document that happens to contain the same substring (Task 11 review,
    /// M4).
    private func section(_ markdown: String, _ header: String) -> String {
        guard let range = markdown.range(of: "## \(header)") else { return "" }
        let after = markdown[range.upperBound...]
        if let nextHeaderRange = after.range(of: "\n## ") {
            return String(after[..<nextHeaderRange.lowerBound])
        }
        return String(after)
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

    func testSelfTestPassDoesNotClaimTrustworthinessWhileABlockerWithholdsTheVerdict() {
        // I2: a passing self-test only proves the rig can recover a KNOWN
        // path within its ceiling. It must not assert "figures below are
        // trustworthy" in the very report that, further down, withholds the
        // verdict because a published row's input path was untrusted — the
        // precise failure the human-partner ruling on the Verdict gate was
        // written against.
        let markdown = renderReport(input(sweep: [row(trusted: false)], soaks: [soak()]))
        XCTAssertTrue(markdown.contains("PASS"))
        XCTAssertFalse(markdown.contains("Figures below are trustworthy"),
                       "an unconditional trust claim must not appear while a blocker is active")
        XCTAssertTrue(markdown.contains("No verdict can be issued"))
    }

    func testCleanRunIssuesAVerdictWithItsBandAndSummary() {
        // I3: every previous verdict-rendering assertion was either a
        // suppression check or a blocker-naming check — nothing pinned that
        // a verdict is actually ISSUED when there are no blockers. Deleting
        // the whole branch that prints the band would have passed all 21
        // original tests; this fails if that happens.
        let markdown = renderReport(input(sweep: [row()], soaks: [soak()]))
        XCTAssertTrue(markdown.contains(Verdict.workable.displayName),
                      "the band actually reached (workable, for a 180 ms median) must be named")
        XCTAssertTrue(markdown.contains(Verdict.workable.summary),
                      "the band's summary text must be printed")
        XCTAssertFalse(markdown.contains("No verdict can be issued"))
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

        // M4: the original assertion here was satisfied by the always-emitted
        // "not measured" sentence in the Clock drift narrative below the
        // table, not by either nil field's own cell — a `?? 0` bug in
        // procLoadPercent's rendering would have stayed green because
        // nothing here checked it. Pin both cells directly instead.
        let driftSection = section(markdown, "Clock drift")
        XCTAssertTrue(driftSection.contains("| 256 | not measured |"),
                      "the drift cell itself, not just the narrative beneath it, must read " +
                      "'not measured'")
        XCTAssertFalse(driftSection.contains("+0.0 ppm"),
                       "a missing drift fit must never render as a measured zero")

        let headlineSection = section(markdown, "Round-trip latency by buffer size")
        XCTAssertTrue(headlineSection.contains("not measured"),
                      "the IOProc load cell must read 'not measured' when procLoadPercent is nil")
        XCTAssertFalse(headlineSection.contains("0.0%"),
                       "a missing load fit must never render as a measured zero percent")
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

    func testUndercountMarkerSurvivesWhenTheSweepOverflowedButTheSoakDidNot() {
        // I1: `runReport` soaks every buffer size, so the soak's count wins
        // the cell on every real run — but the trap can trip during the
        // *sweep* while the soak at the same buffer size stayed clean.
        // Before the fix, reading only the soak's own overflow flag let the
        // marker vanish from exactly the row that gets copy-pasted alone.
        //
        // The assertion is scoped to the headline table section, not the
        // whole document: the Verdict section's blocker description ALSO
        // contains the word "UNDERCOUNT" whenever the sweep row's own
        // overflow flag trips a `.safetyTrapOverflowed` blocker, which it
        // does here regardless of this fix — a whole-document substring
        // check would pass even with the pre-fix table-cell logic restored.
        let tripped = row(engine: engine(overflowed: true))
        let markdown = renderReport(input(sweep: [tripped], soaks: [soak(overflowed: false)]))
        let table = section(markdown, "Round-trip latency by buffer size")
        XCTAssertTrue(table.contains("UNDERCOUNT"),
                      "a sweep-time overflow must not vanish from the table cell because the " +
                      "soak at the same buffer size was clean")
        XCTAssertTrue(table.contains("[soak]"),
                      "the cell must say which measurement window the printed count came from")
    }

    func testNoRealTimeDataIsNotReportedAsAMeasuredZero() {
        // M5: "0 violations measured" and "nothing was ever measured" are
        // different claims. A row whose engine never started, with no soak
        // anywhere in the run, must not read as "Zero allocations detected"
        // — there is no evidence behind that sentence here.
        let noEngineRow = BufferSizeResult(
            bufferFrames: 256, actualOutputBufferFrames: nil, actualInputBufferFrames: nil,
            outputDeviceName: "Test Buds", inputDeviceName: "BlackHole 2ch",
            statistics: nil, validTrials: 0, attemptedTrials: 3,
            verdict: .tooFewTrialsAttempted(valid: 0, attempted: 3, required: 7),
            engine: nil, inputPathTrusted: true, inputPathMicrophone: nil)
        let markdown = renderReport(input(sweep: [noEngineRow], soaks: []))
        XCTAssertTrue(markdown.contains("No real-time safety data was measured"))
        XCTAssertFalse(markdown.contains("Zero allocations detected"))
    }

    func testNegativeGapIsNotAttributedToAACOrJitter() {
        // M6: if the CoreAudio self-reported total exceeds the measured
        // best-case, `best - reported` is negative. Attributing that to AAC
        // encoding and jitter buffering would claim negative delay; it must
        // instead read as a caveat about the self-reported figure.
        let suspect = device(latency: 20000)
        let markdown = renderReport(input(sweep: [row()], soaks: [], output: suspect))
        XCTAssertTrue(markdown.contains("below"))
        XCTAssertFalse(markdown.contains("The gap of"),
                       "a negative gap must not be phrased as a positive one attributed to " +
                       "AAC encoding or jitter buffering")
    }

    func testVerdictSectionUsesADisplayStringNotTheRawIdentifier() {
        // M10: `Verdict.notViable.rawValue` ("notViable") is an internal
        // identifier other code and tests rely on; the rendered document
        // must show operator-facing text instead.
        let tooSlow = row(median: 0.400)
        let markdown = renderReport(input(sweep: [tooSlow], soaks: [soak()]))
        XCTAssertTrue(markdown.contains(Verdict.notViable.displayName))
        XCTAssertFalse(markdown.contains("notViable"))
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
            .appendingPathComponent("anchor-report-\(UUID().uuidString)")
        let path = dir.appendingPathComponent("nested/latency.md").path
        defer { try? FileManager.default.removeItem(at: dir) }

        try writeReport("# hello\n", to: path)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "# hello\n")
    }
}
