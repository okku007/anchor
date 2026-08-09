import CoreAudio
import Foundation

public struct TrialOutcome {
    public let latencySeconds: Double?
    public let snr: Float
    public let rejected: Bool
}

/// Everything that can only be read off a live `PassthroughEngine`.
///
/// Modelled as one optional aggregate rather than as individual fields on
/// `BufferSizeResult` so that a row which never got far enough to start an
/// engine cannot fabricate them (Task 8 review, M2). The catch path used to
/// hardcode `safetyViolations: 0, safetyTrapOverflowed: false`, which is
/// byte-for-byte what a genuinely clean run looks like — an instrument
/// reporting zero because it was never switched on. `nil` here says "not
/// measured" and prints as such.
public struct EngineReading {
    public let safetyViolations: UInt32
    /// True if the real-time thread table overflowed while the trap was armed
    /// — see `PassthroughEngine.safetyTrapOverflowed`. When true,
    /// `safetyViolations` may be an undercount and must not be reported as a
    /// clean pass.
    public let safetyTrapOverflowed: Bool
    /// Ring-buffer and IOProc counters for this buffer size. Carried through
    /// rather than discarded (Task 8 review, I5): overruns, underruns and
    /// standing ring fill are the numbers that diagnose a trial whose
    /// correlation landed somewhere other than the direct arrival, which is
    /// exactly the failure `consensusCount` exists to catch but cannot
    /// explain.
    public let stats: PassthroughStats
}

/// Why a buffer size's figure may — or may not — be published.
///
/// A bare `reliable: Bool` could not distinguish the three ways a row fails,
/// and two of them were being printed identically: a run of `--trials 3`
/// reported `UNRELIABLE — only 3/3 trials valid`, calling a 100% success rate
/// a failure (Task 8 review, D1).
public enum ReliabilityVerdict: Equatable, CustomStringConvertible {

    /// Enough trials survived, and enough of the survivors agree.
    case reliable(consensusTrials: Int, validTrials: Int)

    /// Fewer trials were *attempted* than the bar requires, so no run at this
    /// setting could have qualified however well it went. This is an operator
    /// choice (a deliberately short smoke run), not a measurement failure, and
    /// must not be reported as one.
    case tooFewTrialsAttempted(valid: Int, attempted: Int, required: Int)

    /// Enough were attempted, but too few produced a usable correlation.
    case tooManyTrialsRejected(valid: Int, attempted: Int, required: Int)

    /// Enough trials survived rejection, but they do not describe the same
    /// event — see `consensusCount(_:relativeTolerance:)`.
    case trialsDisagree(consensusTrials: Int, validTrials: Int,
                        requiredConsensus: Int, relativeTolerance: Double)

    public var description: String {
        switch self {
        case .reliable(let consensus, let valid):
            return "\(consensus) of \(valid) valid trials agree"
        case .tooFewTrialsAttempted(let valid, let attempted, let required):
            return """
            NOT PUBLISHED — \(valid)/\(attempted) trials valid, which is not a \
            rejection: reliability needs at least \(required) attempts, so no run at \
            --trials \(attempted) can qualify. Re-run with --trials \(required) or more \
            for a figure that counts.
            """
        case .tooManyTrialsRejected(let valid, let attempted, let required):
            return """
            NOT PUBLISHED — only \(valid) of \(attempted) trials produced a usable \
            correlation and reliability needs at least \(required). Hold one earbud \
            closer to the microphone and keep the room quiet.
            """
        case .trialsDisagree(let consensus, let valid, let required, let tolerance):
            return String(
                format: """
                NOT PUBLISHED — %d trials survived rejection but only %d of them agree \
                to within %.0f%% of one another, and %d must. Survival is not agreement: \
                a confident correlation onto something other than the direct arrival \
                clears every per-trial gate, so a sample this scattered has no \
                trustworthy centre — the median below may be the wrong peak, not the \
                right one.
                """,
                valid, consensus, tolerance * 100, required)
        }
    }

    /// True iff this verdict is `.reliable` — the one case where a figure may
    /// be published. `BufferSizeResult.reliable` and `evaluateSelfTest`'s
    /// `trialsAgree` both read this instead of each re-implementing `if case
    /// .reliable = verdict`, which had drifted into two independent copies of
    /// the same one-line test (Task 10 review, Minor).
    public var isReliable: Bool {
        if case .reliable = self { return true }
        return false
    }
}

/// Number of agreeing trials required out of `validTrials`, rounded up.
///
/// The `1e-9` slack keeps an exact product (0.8 × 10 = 8) from rounding up to
/// 9 on any platform where the multiplication lands a hair above the integer.
/// Never below 1, so a single-trial sample still has to agree with itself.
func requiredConsensusTrials(validTrials: Int, fraction: Double) -> Int {
    guard validTrials > 0 else { return 0 }
    let raw = (fraction * Double(validTrials) - 1e-9).rounded(.up)
    return max(1, Int(raw))
}

/// Decides whether a buffer size's surviving trials may be published as a
/// figure, and if not, which of the three distinct failures occurred.
///
/// Order matters. "Too few attempted" is checked first because it is not a
/// measurement outcome at all — it is the operator asking for fewer trials
/// than the bar needs, and reporting it as a rejection is what produced the
/// self-contradictory `only 3/3 trials valid` line.
///
/// `minimumValidTrials`, `relativeTolerance` and `requiredFraction` are
/// parameters rather than reads of `LatencySweep`'s statics so a test can pin
/// the agreement gate on a three-trial sample without the attempt floor
/// masking it.
func reliabilityVerdict(
    latencies: [Double],
    attemptedTrials: Int,
    minimumValidTrials: Int = LatencySweep.minimumValidTrials,
    relativeTolerance: Double = LatencySweep.consensusRelativeTolerance,
    requiredFraction: Double = LatencySweep.consensusFraction
) -> ReliabilityVerdict {
    let valid = latencies.count
    guard attemptedTrials >= minimumValidTrials else {
        return .tooFewTrialsAttempted(valid: valid, attempted: attemptedTrials,
                                      required: minimumValidTrials)
    }
    guard valid >= minimumValidTrials else {
        return .tooManyTrialsRejected(valid: valid, attempted: attemptedTrials,
                                      required: minimumValidTrials)
    }
    let consensus = consensusCount(latencies, relativeTolerance: relativeTolerance)
    let required = requiredConsensusTrials(validTrials: valid, fraction: requiredFraction)
    guard consensus >= required else {
        return .trialsDisagree(consensusTrials: consensus, validTrials: valid,
                               requiredConsensus: required,
                               relativeTolerance: relativeTolerance)
    }
    return .reliable(consensusTrials: consensus, validTrials: valid)
}

public struct BufferSizeResult {
    public let bufferFrames: UInt32
    /// The buffer size actually observed on the OUTPUT device (the earbuds)
    /// once the engine was running, read back via `DeviceDiscovery.describe`
    /// rather than trusted from the request.
    ///
    /// `DeviceDiscovery.setBufferFrameSize` returning `true` only means the
    /// HAL *accepted* the request — CoreAudio can still clamp it to whatever
    /// range the device actually supports, the same asynchrony that forced a
    /// sample-rate read-back in `PassthroughEngine.init`. Without this field,
    /// a device that silently clamps 64 up to its own minimum would report a
    /// buffer size nobody asked for, and two rows of a sweep could describe
    /// the same actual configuration under different labels. `nil` means the
    /// read-back itself failed (including: construction never got far enough
    /// to start the engine).
    public let actualOutputBufferFrames: UInt32?
    /// The same read-back on the INPUT device (BlackHole).
    ///
    /// `PassthroughEngine.init` sets the buffer size on *both* devices, so
    /// reading back only one half leaves the other free to diverge silently
    /// (Task 8 review, I1). That is not hypothetical: the first hardware
    /// sweep varied by only 7.0 ms across 64 → 512 frames where the chain
    /// model predicts 15–25 ms, and "one of the two devices clamped and never
    /// actually varied" is a leading explanation that reading a single half
    /// could not have distinguished from a genuine result.
    public let actualInputBufferFrames: UInt32?
    public let outputDeviceName: String
    public let inputDeviceName: String
    public let statistics: Statistics?
    public let validTrials: Int
    public let attemptedTrials: Int
    /// Whether this row may be published, and if not, why not.
    public let verdict: ReliabilityVerdict
    /// Live-engine counters, or `nil` when no engine ran for this row.
    public let engine: EngineReading?
    /// False when the sweep was told to proceed despite an unreadable
    /// microphone input-path property (`--allow-unreadable-input-path`).
    /// Every latency in this row is then inflated by an unknown amount.
    public let inputPathTrusted: Bool

    /// The microphone snapshot actually used to compute `inputPathSeconds`
    /// for every trial in this row — the live, re-described snapshot from
    /// `verifiedMicrophoneSnapshot`, not the stale pre-start one. Carried
    /// through so a caller can print the correction it subtracted (the input
    /// path in ms, the four frame counts behind it) instead of asserting a
    /// figure with no way to check what produced it (Task 10 review, I1).
    /// `nil` when no engine ran for this row.
    public let inputPathMicrophone: AudioDeviceInfo?

    /// False when too few trials survived — or too few of the survivors
    /// agreed — to publish a figure. Derived from `verdict` so the two can
    /// never disagree.
    public var reliable: Bool { verdict.isReliable }

    /// `nil` when no engine ran for this row — see `EngineReading`.
    public var safetyViolations: UInt32? { engine?.safetyViolations }
    /// `nil` when no engine ran for this row — see `EngineReading`.
    public var safetyTrapOverflowed: Bool? { engine?.safetyTrapOverflowed }
}

/// Thrown by `LatencySweep` when it cannot trust the numbers it would produce.
public enum LatencySweepError: Error, CustomStringConvertible {
    /// `inputPathSeconds(_:)` sums the microphone's latency, safety-offset,
    /// stream-latency, and buffer-size properties, and every trial subtracts
    /// that sum from the acoustic measurement. Task 4 established that a
    /// property the HAL refuses to answer is defaulted to 0 in
    /// `AudioDeviceInfo`, indistinguishable from a genuine zero reading
    /// unless `unreadableProperties` is also checked. If any of the four are
    /// unreadable here, the subtraction is using a fabricated zero and every
    /// reported latency would be inflated by an unknown amount with no
    /// visible symptom — so the sweep refuses to start rather than publish a
    /// number nobody can trust.
    case unreliableMicrophoneInputPath(name: String, unreadable: [String])

    /// The microphone could not be described at all once its capture IOProc
    /// was live. Distinct from the case above: there is no partial reading to
    /// weigh, the device simply is not answering, so there is nothing for
    /// `--allow-unreadable-input-path` to let through.
    case microphoneVanishedAfterStart(name: String)

    public var description: String {
        switch self {
        case .unreliableMicrophoneInputPath(let name, let unreadable):
            return """
            \(name)'s input-path properties could not all be read: \
            \(unreadable.joined(separator: ", ")) unreadable. inputPathSeconds(...) \
            would default these to 0, silently inflating every reported latency by an \
            unknown amount. Refusing to run rather than publish a figure nobody can trust.

            What to do:
              1. The likeliest cause is macOS blocking microphone access for whatever \
            you are running this from. Open System Settings -> Privacy & Security -> \
            Microphone and switch on your terminal (or Xcode). If a permission prompt \
            appeared and was dismissed, that denial is remembered — you have to grant it \
            here. Quit and reopen the terminal afterwards; the permission is read at \
            process start.
              2. Failing that, confirm the microphone is still present and selectable \
            with `xm5-latency devices`. (An input-only device always shows \
            `stream: (unreadable)` in that listing — it is described at output scope \
            there, so ignore that one line; the sweep reads the input scope.)
              3. If you have checked both and want a figure anyway, re-run with \
            --allow-unreadable-input-path. The sweep will then proceed with the \
            unreadable properties treated as 0 and every row marked untrusted. Those \
            numbers are inflated by an unknown amount and must not be published as a \
            measurement.
            """
        case .microphoneVanishedAfterStart(let name):
            return """
            \(name) could not be described at all after its capture stream started — \
            the HAL is no longer answering property queries for it. This is not a \
            partial reading that could be worked around; the device has most likely \
            been disconnected or reassigned mid-run. Reconnect it and start over.
            """
        }
    }
}

/// Candidate substrings tried in priority order by `findBuiltInMicrophone`.
private let builtInMicrophoneCandidates = ["Built-in", "MacBook", "Microphone"]

/// Pure selection logic behind `findBuiltInMicrophone`: walks `devices` in
/// priority-tier order (all devices matching the first candidate substring,
/// then all matching the second, and so on) and returns the ids of every one
/// that also clears the exclusion filter and reports at least one input
/// channel — in that same priority order, so the caller can fall through to
/// the next candidate if describing the winner fails.
///
/// Factored out of `findBuiltInMicrophone` so this logic — in particular that
/// the earbuds' own microphone is excluded even when its name happens to also
/// contain a matched substring (e.g. some drivers expose it as "WF-1000XM5
/// Microphone") — is testable without enumerating real hardware. `internal`
/// rather than `private` so `@testable import` can reach it, the same reason
/// `DeviceDiscovery.expandSampleRateRanges` is `internal`.
func selectBuiltInMicrophoneCandidateIDs(
    from devices: [(id: AudioObjectID, name: String, inputChannels: Int)],
    excludingNameContaining excluded: String
) -> [AudioObjectID] {
    var result: [AudioObjectID] = []
    for candidate in builtInMicrophoneCandidates {
        for device in devices {
            let lowered = device.name.lowercased()
            guard lowered.contains(candidate.lowercased()) else { continue }
            guard !lowered.contains(excluded.lowercased()) else { continue }
            guard device.inputChannels > 0 else { continue }
            result.append(device.id)
        }
    }
    return result
}

/// Locates the built-in microphone.
///
/// The default input device is deliberately not used: if macOS has selected the
/// earbuds' microphone, reading it would force the A2DP-to-HFP switch this
/// whole measurement exists to avoid.
public func findBuiltInMicrophone(excludingNameContaining excluded: String = "WF-1000XM5")
    -> AudioDeviceInfo? {
    let devices = DeviceDiscovery.all().map {
        (id: $0.id, name: $0.name, inputChannels: $0.inputChannels)
    }
    let candidateIDs = selectBuiltInMicrophoneCandidateIDs(
        from: devices, excludingNameContaining: excluded)
    for id in candidateIDs {
        if let described = DeviceDiscovery.describe(id: id, scope: kAudioObjectPropertyScopeInput) {
            return described
        }
    }
    return nil
}

/// Candidate substrings tried in priority order by
/// `selectBuiltInSpeakerCandidateIndex`, before its "macbook"-only fallback
/// tier.
private let builtInSpeakerCandidates = ["Built-in", "MacBook"]

/// Pure selection logic behind `findBuiltInSpeakers`: walks `devices` in
/// priority-tier order — first every device whose name contains "Built-in"
/// AND either "speaker" or "output", then every device matching "MacBook"
/// under the same requirement — and returns the index of the first one that
/// also reports at least one output channel. Falls back to the index of the
/// first device whose name merely contains "macbook" with output channels
/// once both tiers are exhausted.
///
/// Mirrors `selectBuiltInMicrophoneCandidateIDs`'s shape and its
/// `internal`-for-`@testable` rationale — this is the one piece of
/// `findBuiltInSpeakers` that does not require a live device, so it is
/// factored out to be testable (Task 10 review, I6; the doc comment this
/// replaces incorrectly claimed this selection logic was untestable "for the
/// same reason `findBuiltInMicrophone` is not" — that microphone lookup's own
/// selection logic has been extracted and tested since Task 8). Takes
/// indices rather than `AudioObjectID`s, unlike its microphone counterpart:
/// nothing here needs to fall through to a second candidate at a
/// `DeviceDiscovery.describe` step the way the microphone lookup does, so the
/// index of the single winning device is all `findBuiltInSpeakers` needs
/// back.
func selectBuiltInSpeakerCandidateIndex(
    from devices: [(name: String, outputChannels: Int)]
) -> Int? {
    for candidate in builtInSpeakerCandidates {
        for (index, device) in devices.enumerated() {
            let lowered = device.name.lowercased()
            guard lowered.contains(candidate.lowercased()) else { continue }
            guard lowered.contains("speaker") || lowered.contains("output") else { continue }
            guard device.outputChannels > 0 else { continue }
            return index
        }
    }
    return devices.firstIndex {
        $0.name.lowercased().contains("macbook") && $0.outputChannels > 0
    }
}

/// Locates the MacBook's built-in speakers: the reference output path for
/// `evaluateSelfTest`, chosen because its acoustic delay is known to be
/// small, unlike the Bluetooth path this whole harness exists to measure.
///
/// The selection logic itself lives in `selectBuiltInSpeakerCandidateIndex`
/// and is tested directly; only this function's single `DeviceDiscovery.all()`
/// enumeration is untestable without hardware (Task 10 review, I6).
/// Enumerates once — the code this replaced walked `DeviceDiscovery.all()` up
/// to three times per call, each a full HAL enumeration with multiple
/// property reads per device, where `findBuiltInMicrophone` needs only one.
public func findBuiltInSpeakers() -> AudioDeviceInfo? {
    let devices = DeviceDiscovery.all()
    let candidates = devices.map { (name: $0.name, outputChannels: $0.outputChannels) }
    guard let index = selectBuiltInSpeakerCandidateIndex(from: candidates) else { return nil }
    return devices[index]
}

/// Validates the microphone snapshot re-taken once its capture IOProc is live,
/// and returns the snapshot the trial arithmetic must use.
///
/// The pre-start snapshot cannot be used for `inputPathSeconds`: it is taken
/// before `MicCapture.init` has moved the device to 44100 Hz and before
/// starting IO settles its buffer size and stream latency, so a first run can
/// subtract a stale input path and inflate its figure by roughly 3.5 ms,
/// non-reproducibly (Task 8 review, I3).
///
/// Factored out of `LatencySweep.runOne` so both refusals are testable without
/// a live device.
func verifiedMicrophoneSnapshot(_ redescribed: AudioDeviceInfo?,
                                fallbackName: String,
                                allowUnreadable: Bool) throws -> AudioDeviceInfo {
    guard let redescribed else {
        throw LatencySweepError.microphoneVanishedAfterStart(name: fallbackName)
    }
    guard redescribed.unreadableProperties.isEmpty || allowUnreadable else {
        throw LatencySweepError.unreliableMicrophoneInputPath(
            name: redescribed.name, unreadable: redescribed.unreadableProperties)
    }
    return redescribed
}

/// True when both host-time stamps look like they came from a real
/// `fire()`/`beginCapture()` cycle, rather than sitting at the "nothing has
/// happened yet" sentinel of 0 documented on `ClickSource.emitHostTime` and
/// `MicCapture.startHostTime`.
///
/// Factored out of `LatencySweep.runTrial` so this guard is testable without
/// waiting out the full capture-timeout window — there is no way to drive
/// `MicCapture`'s capturing flag to false without a real IOProc call, since
/// `withCapturedSamples` only exposes read access to the samples, not the
/// state.
func timingLooksValid(emitTicks: UInt64, captureStartTicks: UInt64) -> Bool {
    emitTicks != 0 && captureStartTicks != 0
}

/// True when a correlation exists and clears the SNR bar — the trial's
/// second rejection gate. `nil` covers `crossCorrelate` reporting the
/// signal was too short to contain the template at all.
///
/// Factored out of `LatencySweep.runTrial` for the same reason as
/// `timingLooksValid`: it is a pure decision over a `CorrelationResult?`,
/// directly constructible in a test with no device involved.
func correlationIsAcceptable(_ correlation: CorrelationResult?, threshold: Float) -> Bool {
    guard let correlation else { return false }
    return correlation.snr >= threshold
}

/// Converts a chirp's round-trip timing into a final latency figure: scales
/// the correlation's peak offset (in frames) to host ticks, converts both
/// timestamps to seconds, then subtracts the microphone's own input-path
/// delay and the assumed acoustic flight time.
///
/// This is every number this project publishes — extracted out of
/// `LatencySweep.runTrial` so it can be tested without hardware. Every
/// caller in this file is main-thread; `HostTime.seconds(fromTicks:)` and
/// `.ticksPerFrame(sampleRate:)` are not real-time safe (lazy timebase
/// init), so this function must never be called from an IOProc.
///
/// A negative (or exactly zero) result means the timing model is wrong, not
/// that audio arrived early — such a result is rejected (returns `nil`)
/// rather than published as nonsense.
func computeLatencySeconds(emitTicks: UInt64,
                           captureStartTicks: UInt64,
                           peakOffsetFrames: Int,
                           sampleRate: Double,
                           inputPathSeconds: Double,
                           acousticSeconds: Double) -> Double? {
    let ticksPerFrame = HostTime.ticksPerFrame(sampleRate: sampleRate)
    let arrivalTicks = Double(captureStartTicks) + Double(peakOffsetFrames) * ticksPerFrame

    // Both operands are absolute mach times; Double holds them with far
    // more precision than this measurement needs.
    let elapsed = HostTime.seconds(fromTicks: UInt64(arrivalTicks))
        - HostTime.seconds(fromTicks: emitTicks)

    let latency = elapsed - inputPathSeconds - acousticSeconds

    guard latency > 0 else { return nil }
    return latency
}

public final class LatencySweep {

    public static let snrThreshold: Float = 10.0
    public static let minimumValidTrials = 7

    /// How far apart two trials may sit and still count as describing the same
    /// arrival, as a fraction of the figure itself. See
    /// `consensusCount(_:relativeTolerance:)`.
    ///
    /// 10% is deliberately generous. The first hardware sweep's clean trials
    /// varied by under 2 ms on ~290 ms within a buffer size (0.7%) and by 7 ms
    /// across all four (2.4%), so this leaves roughly an order of magnitude of
    /// headroom for real link jitter. It does *not* need to be tight enough to
    /// separate that sweep's two mis-correlations from each other (679.0 and
    /// 706.6 ms differ by 4%) — `consensusFraction` is what rejects those.
    public static let consensusRelativeTolerance = 0.10

    /// Fraction of the surviving trials that must agree before a figure is
    /// published.
    ///
    /// Pinned by two real samples pulling in opposite directions:
    ///   - `[706.6, 679.0, 290.0]` ms, measured at buffer 64. The two
    ///     mis-correlations are the *majority*, so every statistic taken about
    ///     the centre says the sample is tight. Its largest agreeing subset is
    ///     2 of 3 — 67% — and it must not publish.
    ///   - nine trials near 290 ms plus one near 900 ms. Its largest agreeing
    ///     subset is 9 of 10 — 90% — and it must still publish 290.
    /// 0.8 is the bar between them, and gives whole-trial thresholds that read
    /// sensibly: 6 of 7, 8 of 10, 16 of 20.
    public static let consensusFraction = 0.8

    /// Assumed earbud-to-microphone spacing, and the speed of sound.
    public static let acousticDistanceMetres = 0.10
    public static let speedOfSound = 343.0

    private let blackHole: AudioDeviceInfo
    private let output: AudioDeviceInfo
    private let microphone: AudioDeviceInfo
    private let sampleRate: Double
    private let chirp: [Float]
    /// Escape hatch for the input-path guard (Task 8 review, I7). Off by
    /// default; every row measured with it on is marked `inputPathTrusted:
    /// false` and warned about, because the resulting figures are inflated by
    /// an unknown amount.
    private let allowUnreadableInputPath: Bool

    public init(blackHole: AudioDeviceInfo,
                output: AudioDeviceInfo,
                microphone: AudioDeviceInfo,
                sampleRate: Double = 44100,
                allowUnreadableInputPath: Bool = false) throws {
        // Every trial subtracts inputPathSeconds(microphone) from the
        // acoustic measurement (see computeLatencySeconds above). If any of
        // the four properties behind that sum were unreadable, the
        // subtraction is silently using a fabricated 0 — refuse to run
        // rather than publish an inflated figure with no visible symptom.
        // The operator can override this deliberately; nothing else can.
        guard microphone.unreadableProperties.isEmpty || allowUnreadableInputPath else {
            throw LatencySweepError.unreliableMicrophoneInputPath(
                name: microphone.name, unreadable: microphone.unreadableProperties)
        }

        self.blackHole = blackHole
        self.output = output
        self.microphone = microphone
        self.sampleRate = sampleRate
        self.allowUnreadableInputPath = allowUnreadableInputPath
        self.chirp = Chirp.generate(sampleRate: sampleRate, duration: 0.005,
                                    startHz: 2000, endHz: 8000)
    }

    public func run(bufferSizes: [UInt32], trialsPerSize: Int) -> [BufferSizeResult] {
        var results: [BufferSizeResult] = []
        for bufferFrames in bufferSizes {
            results.append(runOne(bufferFrames: bufferFrames, trials: trialsPerSize))
        }
        return results
    }

    private func runOne(bufferFrames: UInt32, trials: Int) -> BufferSizeResult {
        do {
            let blackHoleInput = DeviceDiscovery.describe(
                id: blackHole.id, scope: kAudioObjectPropertyScopeInput) ?? blackHole

            let engine = try PassthroughEngine(input: blackHoleInput, output: output,
                                               bufferFrames: bufferFrames,
                                               sampleRate: sampleRate)
            engine.installSafetyTrap()
            try engine.start()
            defer { engine.stop() }

            // `setBufferFrameSize` only means the HAL accepted the request —
            // read back what actually took effect, on BOTH devices.
            // `PassthroughEngine.init` sets the size on each of them, so
            // reading one half leaves the other free to clamp silently: a
            // sweep whose rows barely differ is exactly what "only one device
            // actually varied" looks like from the outside (Task 8 review, I1).
            // `DeviceDiscovery.describe` reads the buffer size at global scope
            // whichever scope it is handed — it is a device-wide property — so
            // the scopes below only pick the direction of the other fields.
            let actualOutput = DeviceDiscovery.describe(
                id: output.id, scope: kAudioObjectPropertyScopeOutput)?.bufferFrameSize
            let actualInput = DeviceDiscovery.describe(
                id: blackHoleInput.id, scope: kAudioObjectPropertyScopeInput)?.bufferFrameSize
            reportBufferReadBack(requested: bufferFrames, actual: actualOutput,
                                 deviceName: output.name)
            reportBufferReadBack(requested: bufferFrames, actual: actualInput,
                                 deviceName: blackHoleInput.name)

            let click = try ClickSource(device: blackHole, sampleRate: sampleRate, chirp: chirp)
            try click.start()
            defer { click.stop() }

            let capture = try MicCapture(device: microphone, sampleRate: sampleRate,
                                         capacitySeconds: 1.5)
            try capture.start()
            defer { capture.stop() }

            // Re-describe the microphone now that its capture stream is live:
            // MicCapture.init may have moved it to 44100 Hz, and starting IO
            // settles the buffer size and stream latency that inputPathSeconds
            // sums. The snapshot taken at `measure` startup is stale by this
            // point (Task 8 review, I3).
            let liveMicrophone = try verifiedMicrophoneSnapshot(
                DeviceDiscovery.describe(id: microphone.id,
                                         scope: kAudioObjectPropertyScopeInput),
                fallbackName: microphone.name,
                allowUnreadable: allowUnreadableInputPath)
            let staleInputPath = inputPathSeconds(microphone)
            let liveInputPath = inputPathSeconds(liveMicrophone)
            if liveInputPath != staleInputPath {
                print(String(format: "  buffer %4d: %@'s input path reads %.2f ms with capture " +
                                     "live, not the %.2f ms measured before it started; using " +
                                     "the live figure",
                             bufferFrames, liveMicrophone.name,
                             liveInputPath * 1000, staleInputPath * 1000))
            }

            // Let the chain settle before the first trial; the first buffers
            // after a Bluetooth device starts are not representative.
            Thread.sleep(forTimeInterval: 1.0)

            var latencies: [Double] = []
            var consecutiveRejections = 0

            for trial in 0..<trials {
                let outcome = runTrial(click: click, capture: capture,
                                       microphone: liveMicrophone)
                if let latency = outcome.latencySeconds, !outcome.rejected {
                    latencies.append(latency)
                    consecutiveRejections = 0
                    print(String(format: "  buffer %4d  trial %2d  %.1f ms  (snr %.1f)",
                                 bufferFrames, trial + 1, latency * 1000, outcome.snr))
                } else {
                    consecutiveRejections += 1
                    print(String(format: "  buffer %4d  trial %2d  rejected (snr %.1f)",
                                 bufferFrames, trial + 1, outcome.snr))
                    if consecutiveRejections >= 3 {
                        print("  Three trials in a row failed. Hold one earbud closer to the microphone.")
                        consecutiveRejections = 0
                    }
                }
                // Randomised gap so trials never land in phase with any
                // periodic process on the machine.
                Thread.sleep(forTimeInterval: 0.3 + Double.random(in: 0...0.2))
            }

            // Read every live-engine counter BEFORE returning: the `defer`s
            // above tear the engine down on the way out of this scope, and
            // `rt_trap_uninstall` leaves the violation count in place but the
            // ring buffer does not survive.
            let reading = EngineReading(safetyViolations: engine.safetyViolations,
                                        safetyTrapOverflowed: engine.safetyTrapOverflowed,
                                        stats: engine.stats)

            return BufferSizeResult(
                bufferFrames: bufferFrames,
                actualOutputBufferFrames: actualOutput,
                actualInputBufferFrames: actualInput,
                outputDeviceName: output.name,
                inputDeviceName: blackHoleInput.name,
                statistics: statistics(latencies),
                validTrials: latencies.count,
                attemptedTrials: trials,
                verdict: reliabilityVerdict(latencies: latencies, attemptedTrials: trials),
                engine: reading,
                inputPathTrusted: liveMicrophone.unreadableProperties.isEmpty,
                inputPathMicrophone: liveMicrophone
            )
        } catch {
            print("  buffer \(bufferFrames): \(error)")
            return BufferSizeResult(
                bufferFrames: bufferFrames,
                actualOutputBufferFrames: nil,
                actualInputBufferFrames: nil,
                outputDeviceName: output.name,
                inputDeviceName: blackHole.name,
                statistics: nil,
                validTrials: 0,
                attemptedTrials: trials,
                verdict: reliabilityVerdict(latencies: [], attemptedTrials: trials),
                // Not "zero violations" — no engine ever ran, so there is
                // nothing to report and nothing that may be read as a clean
                // pass (Task 8 review, M2).
                engine: nil,
                // Nothing was measured, so there is no input path to vouch
                // for. Report untrusted whenever the escape hatch was in
                // force rather than claiming a trust this row never earned.
                inputPathTrusted: !allowUnreadableInputPath,
                // No engine ran, so there is no live microphone snapshot to
                // show the correction from.
                inputPathMicrophone: nil
            )
        }
    }

    private func reportBufferReadBack(requested: UInt32, actual: UInt32?, deviceName: String) {
        if let actual, actual != requested {
            print("  buffer \(requested): WARNING — HAL is actually running " +
                  "\(actual) frames on \(deviceName); this row does not " +
                  "measure what its \(requested)-frame label claims")
        } else if actual == nil {
            print("  buffer \(requested): WARNING — could not read back the actual " +
                  "buffer size on \(deviceName) after starting")
        }
    }

    private func runTrial(click: ClickSource, capture: MicCapture,
                          microphone: AudioDeviceInfo) -> TrialOutcome {
        capture.beginCapture()
        click.fire()

        let deadline = Date().addingTimeInterval(3.0)
        while capture.isCapturing && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }

        let emitTicks = click.emitHostTime
        let captureStartTicks = capture.startHostTime
        guard timingLooksValid(emitTicks: emitTicks, captureStartTicks: captureStartTicks) else {
            return TrialOutcome(latencySeconds: nil, snr: 0, rejected: true)
        }

        let correlation = capture.withCapturedSamples { samples, count in
            chirp.withUnsafeBufferPointer { template in
                crossCorrelate(signal: samples, signalCount: count,
                               template: template.baseAddress!, templateCount: template.count)
            }
        }
        guard correlationIsAcceptable(correlation, threshold: Self.snrThreshold),
              let correlation else {
            return TrialOutcome(latencySeconds: nil,
                                snr: correlation?.snr ?? 0, rejected: true)
        }

        let acoustic = Self.acousticDistanceMetres / Self.speedOfSound
        guard let latency = computeLatencySeconds(
            emitTicks: emitTicks,
            captureStartTicks: captureStartTicks,
            peakOffsetFrames: correlation.peakOffsetFrames,
            sampleRate: sampleRate,
            inputPathSeconds: inputPathSeconds(microphone),
            acousticSeconds: acoustic
        ) else {
            return TrialOutcome(latencySeconds: nil, snr: correlation.snr, rejected: true)
        }
        return TrialOutcome(latencySeconds: latency, snr: correlation.snr, rejected: false)
    }
}

/// The verdict of a self-test run against the built-in speakers — a path
/// whose real delay is known to be small. If the harness cannot recover a
/// plausible figure here, its Bluetooth number means nothing (Task 10).
public struct SelfTestResult {
    public let statistics: Statistics?
    /// The reliability verdict for the sample behind `statistics`, carried
    /// through so a caller can explain *why* the trials did or did not
    /// agree — `verdict.description` is already written for operators.
    public let verdict: ReliabilityVerdict
    public let ceilingSeconds: Double
    /// True iff `statistics.median` is positive and under `ceilingSeconds`.
    /// Split out from `passed` so a failure can be attributed to this
    /// condition, `trialsAgree`, or both — "the median exceeds the ceiling"
    /// and "the trials do not agree" are different problems with different
    /// remedies, and conflating them into a bare FAIL would send the
    /// operator down the wrong path.
    public let ceilingCleared: Bool
    /// True iff `verdict` is `.reliable` — the surviving trials agree with
    /// each other, independent of where their centre landed.
    public let trialsAgree: Bool

    /// True only when BOTH `ceilingCleared` and `trialsAgree` hold
    /// (human-partner ruling). The brief's original condition checked only
    /// the median against the ceiling, which would print PASS on trials that
    /// do not agree with each other — precisely the data Task 8's
    /// reliability gate exists to reject.
    ///
    /// Computed, not stored (Task 10 review, Minor) — mirrors
    /// `BufferSizeResult.reliable`, which is a computed property specifically
    /// so its verdict and its bool "can never disagree" (LatencySweep.swift,
    /// see that doc comment). A stored `passed` relied on `evaluateSelfTest`
    /// being the only constructor to keep all three fields consistent.
    public var passed: Bool { ceilingCleared && trialsAgree }
}

/// The built-in speaker path traverses BlackHole and two device buffers but no
/// radio link. Anything above 60 ms means the rig is measuring something other
/// than what it thinks, and its Bluetooth figure cannot be trusted.
///
/// `passed` requires both `ceilingCleared` and `trialsAgree` (human-partner
/// ruling) — see `SelfTestResult.passed`'s doc comment for why a ceiling pass
/// alone is not enough.
public func evaluateSelfTest(_ statistics: Statistics?,
                             verdict: ReliabilityVerdict,
                             ceilingSeconds: Double = 0.060) -> SelfTestResult {
    let ceilingCleared = (statistics?.median).map { $0 > 0 && $0 < ceilingSeconds } ?? false
    return SelfTestResult(statistics: statistics,
                          verdict: verdict,
                          ceilingSeconds: ceilingSeconds,
                          ceilingCleared: ceilingCleared,
                          trialsAgree: verdict.isReliable)
}
