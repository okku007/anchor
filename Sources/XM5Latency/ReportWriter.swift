import Foundation

public enum Verdict: String {
    case good
    case workable
    case marginal
    case notViable

    /// Operator-facing text for the rendered report. `rawValue` stays the
    /// bare identifier (`"notViable"`) other code and tests rely on; this is
    /// the only string that belongs in a document a human reads (Task 11
    /// review, M10).
    public var displayName: String {
        switch self {
        case .good: return "Good"
        case .workable: return "Workable"
        case .marginal: return "Marginal"
        case .notViable: return "Not viable"
        }
    }

    public var summary: String {
        switch self {
        case .good:
            return "Good. Proceed to Stage 1 with confidence."
        case .workable:
            return "Workable. The effect will be noticeable but usable. Proceed to Stage 1."
        case .marginal:
            return """
            Marginal. BUILD_SPEC §5 does not define this band; it sits between
            "workable" and "stop". Report to the project owner before starting
            Stage 1.
            """
        case .notViable:
            return """
            Above the 250 ms threshold. Stop. BUILD_SPEC §5 requires reporting
            back before any Stage 1 work, and no amount of rendering quality
            compensates for this.
            """
        }
    }
}

public func verdict(medianSeconds: Double) -> Verdict {
    switch medianSeconds {
    case ..<0.120: return .good
    case ..<0.200: return .workable
    case ..<0.250: return .marginal
    default: return .notViable
    }
}

/// A reason the headline verdict must be withheld (human-partner ruling,
/// 2026-08-08).
///
/// Every measurement is still published; what is withheld is the go/no-go
/// call. A verdict is a claim about the *product*, and none of these three
/// conditions leaves the harness able to make one: the rig never proved it
/// can measure a known path, the figure is inflated by an unknown amount, or
/// the real-time evidence is an admitted undercount.
public enum VerdictBlocker: Equatable, CustomStringConvertible {

    /// The rig self-test did not pass, so nothing downstream of it is trusted.
    case selfTestFailed

    /// Rows that would be published ran with an unreadable microphone
    /// input-path property, whose fabricated 0 inflates every latency in them.
    case inputPathUntrusted(bufferFrames: [UInt32])

    /// The real-time thread table overflowed, so a reported violation count
    /// means "we stopped counting", not "clean".
    case safetyTrapOverflowed(bufferFrames: [UInt32])

    public var description: String {
        switch self {
        case .selfTestFailed:
            return """
            The rig self-test failed. The harness never demonstrated that it can \
            recover a latency it already knows, so it cannot be trusted to report \
            one it does not. Fix the self-test first — every figure in this report \
            depends on it.
            """
        case .inputPathUntrusted(let buffers):
            let list = buffers.map(String.init).joined(separator: ", ")
            return """
            Buffer size(s) \(list) were measured with --allow-unreadable-input-path \
            in force. At least one of the microphone's four input-path properties \
            could not be read and was defaulted to 0, so the subtraction those rows \
            depend on used a fabricated number and every latency in them is inflated \
            by an unknown amount.
            """
        case .safetyTrapOverflowed(let buffers):
            let list = buffers.map(String.init).joined(separator: ", ")
            return """
            The real-time thread table overflowed during buffer size(s) \(list). \
            The reported allocation count is an UNDERCOUNT, not a clean result, so \
            BUILD_SPEC §2.3's Swift-on-the-render-path decision cannot be settled \
            from this run.
            """
        }
    }
}

/// Ordered deterministically (self-test, then trust, then RT) so the report
/// reads the same way twice and the tests can compare whole arrays.
public func verdictBlockers(sweep: [BufferSizeResult],
                            soaks: [SoakResult],
                            selfTest: SelfTestResult) -> [VerdictBlocker] {
    var blockers: [VerdictBlocker] = []

    if !selfTest.passed { blockers.append(.selfTestFailed) }

    // Only rows that could actually be published can corrupt a verdict; an
    // unreliable row never enters the calculation in the first place.
    let untrusted = sweep.filter { $0.reliable && !$0.inputPathTrusted }
        .map(\.bufferFrames)
    if !untrusted.isEmpty { blockers.append(.inputPathUntrusted(bufferFrames: untrusted)) }

    // The RT claim is branch-wide, so an overflow anywhere invalidates it —
    // including one that tripped during the sweep with no soak at that size.
    var overflowed = sweep.filter { $0.safetyTrapOverflowed == true }.map(\.bufferFrames)
    overflowed += soaks.filter(\.safetyTrapOverflowed).map(\.bufferFrames)
    let distinct = Array(Set(overflowed)).sorted()
    if !distinct.isEmpty { blockers.append(.safetyTrapOverflowed(bufferFrames: distinct)) }

    return blockers
}

public struct ReportInput {
    public let generatedAt: String
    public let outputDevice: AudioDeviceInfo
    public let inputDevice: AudioDeviceInfo
    public let microphone: AudioDeviceInfo
    public let sweep: [BufferSizeResult]
    public let soaks: [SoakResult]
    public let selfTest: SelfTestResult
    /// The rate the run actually used — threaded from one binding in
    /// `runReport` into `LatencySweep`, `runSoak` and here, so the three
    /// cannot disagree. Never a literal.
    public let sampleRate: Double

    public init(generatedAt: String, outputDevice: AudioDeviceInfo,
                inputDevice: AudioDeviceInfo, microphone: AudioDeviceInfo,
                sweep: [BufferSizeResult], soaks: [SoakResult],
                selfTest: SelfTestResult, sampleRate: Double) {
        self.generatedAt = generatedAt
        self.outputDevice = outputDevice
        self.inputDevice = inputDevice
        self.microphone = microphone
        self.sweep = sweep
        self.soaks = soaks
        self.selfTest = selfTest
        self.sampleRate = sampleRate
    }
}

/// `internal` rather than `private` so `@testable import` can reach it — a
/// test that asserts on a rendered figure must format it the same way the
/// report did, or it pins the formatter instead of the value. Same rationale
/// as `selectBuiltInMicrophoneCandidateIDs` being `internal`.
func ms(_ seconds: Double) -> String {
    String(format: "%.1f", seconds * 1000)
}

public func renderReport(_ input: ReportInput) -> String {
    var out = ""

    // Computed once, up front, from `input` alone — recomputed here rather
    // than threaded in as a parameter, so nothing downstream can bypass the
    // gate (see the Verdict section). Needed early too: the self-test PASS
    // sentence must not assert a trustworthiness claim that a blocker
    // elsewhere in this same run contradicts (Task 11 review, I2).
    let blockers = verdictBlockers(sweep: input.sweep, soaks: input.soaks,
                                   selfTest: input.selfTest)

    out += "# Stage 0 — measured latency\n\n"
    out += "Generated \(input.generatedAt) by `xm5-latency report`.\n\n"
    out += "Output device: **\(input.outputDevice.name)**  \n"
    out += "Input device: **\(input.inputDevice.name)**  \n"
    out += "Capture device: **\(input.microphone.name)**  \n"
    out += "Sample rate: **\(Int(input.sampleRate)) Hz**\n\n"

    // --- Rig validation, first: nothing below it means anything without it.
    out += "## Rig self-test\n\n"
    out += "Identical measurement run against the built-in speakers, whose latency is "
    out += "known to be small. This validates the harness before it is allowed to judge "
    out += "the product.\n\n"
    if let stats = input.selfTest.statistics {
        out += "Median **\(ms(stats.median)) ms**, σ \(ms(stats.standardDeviation)) ms, "
        out += "\(stats.sampleCount) valid trials. Ceiling "
        out += "\(Int(input.selfTest.ceilingSeconds * 1000)) ms.\n\n"
    } else {
        out += "No valid trials.\n\n"
    }
    if input.selfTest.passed {
        // The self-test only proves the rig can recover a KNOWN path within
        // its ceiling — it says nothing about an untrusted input path or an
        // overflowed RT trap elsewhere in this same run. Asserting
        // unconditional trustworthiness here, in a quotable sentence, is
        // exactly what the human-partner ruling on the Verdict gate exists
        // to prevent (Task 11 review, I2): defer the trustworthiness call to
        // the Verdict section, which is where every blocker is actually
        // checked.
        out += "**PASS** — the rig recovered a known-small latency within its ceiling."
        if blockers.isEmpty {
            out += " Figures below are trustworthy.\n\n"
        } else {
            out += " See **Verdict** below: other conditions still withhold the headline call.\n\n"
        }
    } else {
        // Two conditions, reported separately: a ceiling miss and disagreeing
        // trials are different problems with different remedies.
        out += "**FAIL** — every figure below is suspect.\n\n"
        if !input.selfTest.ceilingCleared {
            out += "- The median did not clear the "
            out += "\(Int(input.selfTest.ceilingSeconds * 1000)) ms ceiling, so the rig "
            out += "recovered something other than the built-in speaker path.\n"
        }
        if !input.selfTest.trialsAgree {
            out += "- \(input.selfTest.verdict.description)\n"
        }
        out += "\n"
    }

    // --- The headline table.
    out += "## Round-trip latency by buffer size\n\n"
    out += "| Buffer | Median | Min | Max | σ | Valid | Dropouts | IOProc load | RT violations |\n"
    out += "|---:|---:|---:|---:|---:|---:|---:|---:|---:|\n"
    for row in input.sweep {
        let soak = input.soaks.first { $0.bufferFrames == row.bufferFrames }
        let dropouts = soak.map { "\($0.overruns + $0.underruns)" } ?? "—"
        let load = soak.map { s in
            s.procLoadPercent.map { String(format: "%.1f%%", $0) } ?? "not measured"
        } ?? "—"

        // `runReport` soaks every buffer size, so `soak` exists on every real
        // run and the count below always comes from the soak's window, not
        // the sweep's — but the trap can trip during either window
        // independently, so BOTH flags must be checked. Reading only the
        // window that supplied the count let a sweep-time overflow vanish
        // from the one cell that gets copy-pasted alone (Task 11 review, I1).
        let count: UInt32?
        let window: String
        if let soak {
            count = soak.safetyViolations
            window = "soak"
        } else {
            count = row.safetyViolations
            window = "sweep"
        }
        let overflowed = (soak?.safetyTrapOverflowed ?? false) || row.safetyTrapOverflowed == true
        // The marker rides on the number itself: a single table row gets
        // copy-pasted without whatever line sits beneath it. The window tag
        // says which measurement produced the count, since the two windows
        // can now disagree about whether it overflowed.
        let violations = count.map { "\($0) [\(window)]\(overflowed ? " (possible UNDERCOUNT)" : "")" } ?? "—"

        if let stats = row.statistics, row.reliable {
            out += "| \(row.bufferFrames) | \(ms(stats.median)) ms | \(ms(stats.minimum)) ms "
            out += "| \(ms(stats.maximum)) ms | \(ms(stats.standardDeviation)) ms "
            out += "| \(row.validTrials)/\(row.attemptedTrials) | \(dropouts) | \(load) "
            out += "| \(violations) |\n"
        } else {
            out += "| \(row.bufferFrames) | not published | — | — | — "
            out += "| \(row.validTrials)/\(row.attemptedTrials) | \(dropouts) | \(load) "
            out += "| \(violations) |\n"
        }
    }

    out += "\nMedian rather than mean: a single mis-correlated trial must not move the "
    out += "headline figure. σ is the spread of that row's surviving trials about their "
    out += "mean — it mixes genuine Bluetooth jitter with correlation error and with any "
    out += "mis-correlated trial that survived rejection, so read it as a consistency "
    out += "indicator rather than as a jitter measurement.\n\n"

    // --- Annotations that do not fit in a cell.
    let unpublished = input.sweep.filter { !$0.reliable }
    if !unpublished.isEmpty {
        out += "**Rows not published:**\n\n"
        for row in unpublished {
            out += "- \(row.bufferFrames) frames — \(row.verdict.description)\n"
        }
        out += "\n"
    }

    let clamped = input.sweep.filter {
        $0.actualOutputBufferFrames != $0.bufferFrames
            || $0.actualInputBufferFrames != $0.bufferFrames
    }
    if !clamped.isEmpty {
        out += "**Buffer sizes the hardware did not honour:**\n\n"
        for row in clamped {
            let outActual = row.actualOutputBufferFrames.map(String.init) ?? "unreadable"
            let inActual = row.actualInputBufferFrames.map(String.init) ?? "unreadable"
            out += "- Requested \(row.bufferFrames): the output device is actually running "
            out += "\(outActual), the input device \(inActual). "
            out += "CoreAudio clamps to what the device supports, so this row does not "
            out += "measure what its label claims.\n"
        }
        out += "\n"
    }

    let untrusted = input.sweep.filter { !$0.inputPathTrusted }
    if !untrusted.isEmpty {
        out += "**Rows measured with an untrusted input path:** "
        out += untrusted.map { "\($0.bufferFrames)" }.joined(separator: ", ")
        out += ". `--allow-unreadable-input-path` was in force and at least one microphone "
        out += "property was defaulted to 0, so these latencies are inflated by an unknown "
        out += "amount.\n\n"
    }

    // --- Findings spec §8 requires beyond the table.
    out += "## Supported sample rates\n\n"
    let rates = input.outputDevice.availableSampleRates
        .map { String(format: "%.0f", $0) }.joined(separator: ", ")
    out += "\(input.outputDevice.name): \(rates.isEmpty ? "none reported" : rates) Hz\n\n"

    // 1. Is the measurement itself sound?
    if !input.outputDevice.availableSampleRates.contains(input.sampleRate) {
        out += "**\(Int(input.sampleRate)) Hz is not natively available on this device.** "
        out += "CoreAudio therefore inserted a sample-rate converter inside the measured "
        out += "path, and the converter's own latency is buried in every figure above with "
        out += "no way to subtract it. Re-run at a rate the device actually offers.\n\n"
    }
    // 2. Independently: does Stage 1's HRIR assumption survive?
    if !input.outputDevice.availableSampleRates.contains(48000) {
        out += "**48 kHz is unavailable on this device.** BUILD_SPEC §5 chose 48 kHz "
        out += "because it matches the SADIE HRIRs and avoids resampling; that assumption "
        out += "does not hold here, so Stage 1 needs a resampler between the "
        out += "SADIE HRIRs and the output device. This is a Stage 1 design consequence, "
        out += "not a defect in the measurement above.\n\n"
    }

    out += "## CoreAudio self-reported latency\n\n"
    let reported = inputPathSeconds(input.outputDevice)
    out += "\(input.outputDevice.name) reports \(input.outputDevice.latencyFrames) frames "
    out += "device latency, \(input.outputDevice.safetyOffsetFrames) safety offset, "
    out += "\(input.outputDevice.streamLatencyFrames) stream latency, "
    out += "\(input.outputDevice.bufferFrameSize) buffer — **\(ms(reported)) ms** total.\n\n"
    if !input.outputDevice.unreadableProperties.isEmpty {
        out += "Caveat: the HAL refused to answer for "
        out += input.outputDevice.unreadableProperties.joined(separator: ", ")
        out += ", which are counted as 0 above. That total is a floor, not a reading.\n\n"
    }
    if let best = input.sweep.filter({ $0.reliable })
        .compactMap({ $0.statistics?.median }).min() {
        out += "Measured best-case is \(ms(best)) ms. "
        let gap = best - reported
        if gap >= 0 {
            out += "The gap of **\(ms(gap)) ms** is delay invisible to software: AAC encoding "
            out += "and the earbuds' jitter buffer. This is why the software-only estimate was "
            out += "rejected as a measurement method.\n\n"
        } else {
            // A negative gap means the acoustic measurement came in BELOW
            // what CoreAudio itself reports for the device — attributing
            // that to AAC encoding or jitter buffering would claim negative
            // delay. Flag the self-reported figure as suspect instead
            // (Task 11 review, M6).
            out += "This is **below** the device's own \(ms(reported)) ms self-report, which "
            out += "should not happen if that figure were complete. Treat the CoreAudio "
            out += "self-report above as unreliable for this device rather than attributing "
            out += "the difference to AAC encoding or jitter buffering.\n\n"
        }
    }

    out += "## Clock drift\n\n"
    if input.soaks.isEmpty {
        out += "Not measured.\n\n"
    } else {
        out += "| Buffer | Drift | Overruns | Underruns | Max IOProc |\n"
        out += "|---:|---:|---:|---:|---:|\n"
        for soak in input.soaks {
            let drift = soak.driftPPM.map { String(format: "%+.1f ppm", $0) } ?? "not measured"
            out += "| \(soak.bufferFrames) | \(drift) | \(soak.overruns) | \(soak.underruns) | "
            out += String(format: "%.1f µs |\n", soak.maxProcSeconds * 1e6)
        }
        out += "\nBlackHole and the output device run on unsynchronised clocks. Stage 0 "
        out += "measures this drift but deliberately does not correct it — correction is "
        out += "Stage 1's problem, and this figure is what its design should be based on. "
        out += "A drift shown as \"not measured\" means no line could be fitted; it is not "
        out += "a reading of zero.\n\n"
    }

    out += "## Real-time safety\n\n"
    let overflowedAnywhere = input.soaks.contains(where: \.safetyTrapOverflowed)
        || input.sweep.contains { $0.safetyTrapOverflowed == true }
    let totalViolations = input.soaks.reduce(UInt32(0)) { $0 + $1.safetyViolations }
        + input.sweep.compactMap(\.safetyViolations).reduce(UInt32(0), +)
    // "0 violations" and "no engine ever ran to count them" are different
    // claims — the former is evidence, the latter is a silent instrument.
    // Collapsing them into the same "Zero allocations detected" sentence is
    // the same defect this branch has now logged repeatedly for other nil
    // fields (Task 11 review, M5).
    let measured = !input.soaks.isEmpty || input.sweep.contains { $0.engine != nil }

    if overflowedAnywhere {
        out += "**The real-time thread table overflowed, so the reported count of "
        out += "\(totalViolations) is a possible UNDERCOUNT.** The trap tracks a "
        out += "fixed-size table of thread IDs; once it overflows, a low number means "
        out += "\"we stopped counting\", not \"we were clean\". BUILD_SPEC §2.3's decision "
        out += "to write the render path in Swift cannot be settled from this run.\n\n"
    } else if !measured {
        out += "**No real-time safety data was measured** — no soak ran and no sweep row "
        out += "started an engine. This is not evidence of a clean pass; it is an empty "
        out += "instrument, and BUILD_SPEC §2.3's decision cannot be settled from this run.\n\n"
    } else if totalViolations == 0 {
        out += "Zero allocations detected on any audio thread across every soak. This is the "
        out += "evidence the spec §2.3 decision to write the render path in Swift rests on; "
        out += "the Stage 1 reversal to C is not indicated.\n\n"
    } else {
        out += "**\(totalViolations) allocations detected on audio threads.** Spec §2.3's "
        out += "reversal condition is met: the render path should move to C at Stage 1.\n\n"
    }

    out += "## Assumptions\n\n"
    // Interpolated from the real constants rather than hardcoded, so this
    // sentence cannot drift silently out of sync with what the measurement
    // actually assumed (Task 11 review, M7).
    let acousticSeconds = LatencySweep.acousticDistanceMetres / LatencySweep.speedOfSound
    out += "- Earbud-to-microphone spacing assumed "
    out += "\(String(format: "%.2f", LatencySweep.acousticDistanceMetres)) m "
    out += "(\(String(format: "%.2f", acousticSeconds * 1000)) ms of flight time, subtracted).\n"

    // The correction the trials ACTUALLY subtracted is the live, post-start
    // snapshot each row carries, not the pre-run one in `input.microphone`.
    // Stating the pre-run figure while the trials used another would assert a
    // correction the run never applied (Task 10 review, I1 — one layer up).
    let liveCorrections = Set(input.sweep.compactMap(\.inputPathMicrophone)
        .map { inputPathSeconds($0) })
    let statedCorrection = inputPathSeconds(input.microphone)
    out += "- Built-in microphone path latency taken from CoreAudio and subtracted. "
    switch liveCorrections.count {
    case 0:
        out += "No row recorded the snapshot it used; the pre-run reading was "
        out += "\(ms(statedCorrection)) ms.\n"
    case 1:
        let live = liveCorrections.first!
        out += "Every row subtracted **\(ms(live)) ms**"
        if live != statedCorrection {
            out += ", which differs from the \(ms(statedCorrection)) ms read before the "
            out += "run — the live, post-start snapshot is the one the arithmetic used"
        }
        out += ". These figures are reliable for built-in devices, which is what makes "
        out += "the subtraction sound.\n"
    default:
        let list = liveCorrections.sorted().map { "\(ms($0)) ms" }.joined(separator: ", ")
        out += "**Rows did not all subtract the same correction** (\(list)). The "
        out += "microphone's reported path changed during the run, so rows are not "
        out += "directly comparable with each other.\n"
    }

    out += "- Sub-sample correlation interpolation omitted; one frame at "
    out += "\(Int(input.sampleRate)) Hz is \(String(format: "%.1f", 1e6 / input.sampleRate)) µs, "
    out += "far below the precision this measurement needs.\n\n"

    out += "## Verdict\n\n"
    // `blockers` was computed once, at the top of this function, from `input`
    // alone — reused here rather than recomputed, but still not accepted as
    // a parameter, so nothing outside `renderReport` can bypass the gate.
    if !blockers.isEmpty {
        out += "**No verdict can be issued from this run.**\n\n"
        for blocker in blockers {
            out += "- \(blocker.description)\n\n"
        }
        out += "Every measurement above is printed in full so the run is not wasted, but "
        out += "nothing here licenses a go/no-go decision on Stage 1 until these are "
        out += "resolved.\n"
    } else if let best = input.sweep.filter({ $0.reliable })
        .compactMap({ $0.statistics?.median }).min() {
        let call = verdict(medianSeconds: best)
        out += "Best reliable median: **\(ms(best)) ms** → **\(call.displayName)**\n\n"
        out += "\(call.summary)\n"
    } else {
        out += "No reliable measurement was obtained. Re-run before drawing any conclusion.\n"
    }
    return out
}

public func writeReport(_ markdown: String, to path: String) throws {
    let url = URL(fileURLWithPath: path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try markdown.write(to: url, atomically: true, encoding: .utf8)
}
