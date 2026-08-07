import CoreAudio
import Foundation

public struct TrialOutcome {
    public let latencySeconds: Double?
    public let snr: Float
    public let rejected: Bool
}

public struct BufferSizeResult {
    public let bufferFrames: UInt32
    /// The buffer size actually observed on the output device once the
    /// engine was running, read back via `DeviceDiscovery.describe` rather
    /// than trusted from the request.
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
    public let actualBufferFrames: UInt32?
    public let statistics: Statistics?
    public let validTrials: Int
    public let attemptedTrials: Int
    /// False when too few trials survived to publish a figure.
    public let reliable: Bool
    public let safetyViolations: UInt32
    /// True if the real-time thread table overflowed while the trap was
    /// armed for this buffer size — see `PassthroughEngine.safetyTrapOverflowed`.
    /// When true, `safetyViolations` may be an undercount and must not be
    /// reported as a clean pass.
    public let safetyTrapOverflowed: Bool
}

/// Thrown by `LatencySweep.init` when the sweep cannot trust the numbers it
/// would produce.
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

    public var description: String {
        switch self {
        case .unreliableMicrophoneInputPath(let name, let unreadable):
            return """
            \(name)'s input-path properties could not all be read: \
            \(unreadable.joined(separator: ", ")) unreadable. inputPathSeconds(...) \
            would default these to 0, silently inflating every reported latency by an \
            unknown amount. Refusing to run rather than publish a figure nobody can trust.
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
    /// Assumed earbud-to-microphone spacing, and the speed of sound.
    public static let acousticDistanceMetres = 0.10
    public static let speedOfSound = 343.0

    private let blackHole: AudioDeviceInfo
    private let output: AudioDeviceInfo
    private let microphone: AudioDeviceInfo
    private let sampleRate: Double
    private let chirp: [Float]

    public init(blackHole: AudioDeviceInfo,
                output: AudioDeviceInfo,
                microphone: AudioDeviceInfo,
                sampleRate: Double = 44100) throws {
        // Every trial subtracts inputPathSeconds(microphone) from the
        // acoustic measurement (see computeLatencySeconds above). If any of
        // the four properties behind that sum were unreadable, the
        // subtraction is silently using a fabricated 0 — refuse to run
        // rather than publish an inflated figure with no visible symptom.
        guard microphone.unreadableProperties.isEmpty else {
            throw LatencySweepError.unreliableMicrophoneInputPath(
                name: microphone.name, unreadable: microphone.unreadableProperties)
        }

        self.blackHole = blackHole
        self.output = output
        self.microphone = microphone
        self.sampleRate = sampleRate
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
            // read back what actually took effect. Read from the OUTPUT
            // (XM5) device rather than BlackHole: it is the real Bluetooth
            // endpoint and by far the more likely of the two to clamp a
            // requested size to its own supported range, since BlackHole is
            // a virtual loopback driver that in practice accepts whatever
            // size it is configured with. It is also the device whose IOProc
            // cadence actually gates delivery into the acoustic path this
            // sweep measures, which is what a buffer-size sweep is about.
            let actualBufferFrames = DeviceDiscovery.describe(
                id: output.id, scope: kAudioObjectPropertyScopeOutput)?.bufferFrameSize
            if let actualBufferFrames, actualBufferFrames != bufferFrames {
                print("  buffer \(bufferFrames): WARNING — HAL is actually running " +
                      "\(actualBufferFrames) frames on \(output.name); this row does not " +
                      "measure what its \(bufferFrames)-frame label claims")
            } else if actualBufferFrames == nil {
                print("  buffer \(bufferFrames): WARNING — could not read back the actual " +
                      "buffer size on \(output.name) after starting")
            }

            let click = try ClickSource(device: blackHole, sampleRate: sampleRate, chirp: chirp)
            try click.start()
            defer { click.stop() }

            let capture = try MicCapture(device: microphone, sampleRate: sampleRate,
                                         capacitySeconds: 1.5)
            try capture.start()
            defer { capture.stop() }

            // Let the chain settle before the first trial; the first buffers
            // after a Bluetooth device starts are not representative.
            Thread.sleep(forTimeInterval: 1.0)

            var latencies: [Double] = []
            var consecutiveRejections = 0

            for trial in 0..<trials {
                let outcome = runTrial(click: click, capture: capture)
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

            return BufferSizeResult(
                bufferFrames: bufferFrames,
                actualBufferFrames: actualBufferFrames,
                statistics: statistics(latencies),
                validTrials: latencies.count,
                attemptedTrials: trials,
                reliable: latencies.count >= Self.minimumValidTrials,
                safetyViolations: engine.safetyViolations,
                safetyTrapOverflowed: engine.safetyTrapOverflowed
            )
        } catch {
            print("  buffer \(bufferFrames): \(error)")
            return BufferSizeResult(bufferFrames: bufferFrames, actualBufferFrames: nil,
                                    statistics: nil, validTrials: 0, attemptedTrials: trials,
                                    reliable: false, safetyViolations: 0,
                                    safetyTrapOverflowed: false)
        }
    }

    private func runTrial(click: ClickSource, capture: MicCapture) -> TrialOutcome {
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
