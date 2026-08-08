import CoreAudio
import Foundation

public struct SoakResult {
    public let bufferFrames: UInt32
    /// The buffer size actually observed on the OUTPUT device (the earbuds)
    /// once the engine was running, read back via `DeviceDiscovery.describe`
    /// rather than trusted from the request.
    ///
    /// `DeviceDiscovery.setBufferFrameSize` (called inside
    /// `PassthroughEngine.init`) returning `true` only means the HAL
    /// *accepted* the request — CoreAudio can still clamp it, the same kind
    /// of asynchrony that forced a sample-rate read-back in
    /// `PassthroughEngine.init` itself. `procLoadPercent` is computed from
    /// this figure, not from the request: a clamped 64 -> 512 would
    /// otherwise make that row's load figure look 8x more favourable than
    /// the configuration actually running (Task 9 fix round 1, I2). `nil`
    /// means the read-back itself failed.
    public let actualOutputBufferFrames: UInt32?
    /// The same read-back on the INPUT device (BlackHole). Carried for the
    /// same reason `BufferSizeResult` carries both halves: reading only one
    /// leaves the other free to diverge silently.
    public let actualInputBufferFrames: UInt32?
    public let seconds: Double
    public let overruns: UInt64
    public let underruns: UInt64
    /// Relative clock error between the two devices, in parts per million.
    /// Positive means the input device is producing frames faster than the
    /// output is consuming them (equivalently: if the ring's fill level were
    /// unclamped, it would be rising).
    ///
    /// `nil` when too few samples were taken to fit a line — fewer than two,
    /// e.g. a degenerate run — which must never be reported as a measured
    /// zero (Task 9 fix round 1, I3).
    public let driftPPM: Double?
    public let meanProcSeconds: Double
    public let maxProcSeconds: Double
    /// Mean IOProc duration as a percentage of the time available per buffer,
    /// computed from `actualOutputBufferFrames`. This is the meaningful CPU
    /// figure for audio work — process-wide CPU would be dominated by
    /// everything that is not the audio thread.
    ///
    /// `nil` when the actual output buffer size could not be read back (so
    /// the time budget it would be divided by is itself unknown) — never
    /// reported as a measured zero (Task 9 fix round 1, I3).
    public let procLoadPercent: Double?
    public let safetyViolations: UInt32
    /// True if the real-time thread table overflowed while the trap was armed
    /// — see `PassthroughEngine.safetyTrapOverflowed`. When true,
    /// `safetyViolations` may be an undercount and must not be reported as a
    /// clean pass: the trap tracks a fixed-size table of thread IDs, and a
    /// reported 0 after an overflow means "we stopped counting", not "clean"
    /// (Task 8 review, I2 and M2 — the same defect, an instrument going
    /// silent rather than reporting).
    public let safetyTrapOverflowed: Bool
}

/// Signed frame differential between the two devices' cumulative frame
/// counts, used as the drift fit's y-axis (see `SoakResult.driftPPM`).
///
/// `framesIn` and `framesOut` (`passthroughInputProc`/`passthroughOutputProc`
/// in `PassthroughEngine.swift`) both increment unconditionally regardless of
/// overrun or underrun, so their difference is an *unclamped* comparison of
/// the two devices' clocks — unlike `ringFillFrames`, which the ring clamps
/// at both ends: on underrun `ringRead` does not advance `readIndex`, and on
/// overrun `ringWrite` does not advance `writeIndex`. A soak that runs long
/// enough for real drift to fill or drain the ring would otherwise see its
/// fitted slope collapse to zero once clamping takes over — exactly the
/// regime a long soak exists to observe (Task 9 fix round 1, I1).
///
/// Converting each operand to `Int64` before subtracting — rather than
/// subtracting the `UInt64`s first — matters: when the output leads the
/// input, `framesIn - framesOut` as `UInt64` arithmetic wraps around to a
/// huge unsigned value, and converting *that* to a signed type traps. This
/// branch was already bitten by the same shape of bug once (Task 1 review).
/// Both counts stay far below `Int64.max` for any run this project performs
/// (reaching it at 44.1 kHz takes several million years), so the `Int64`
/// conversions themselves cannot overflow.
func frameDifferential(framesIn: UInt64, framesOut: UInt64) -> Double {
    Double(Int64(framesIn) - Int64(framesOut))
}

/// Reduces one soak run's raw samples and final engine counters into a
/// `SoakResult`. Pure and free of any device access, so the arithmetic this
/// task exists to publish — the drift fit and the load percentage — is
/// testable against a synthetic `PassthroughStats` and synthetic sample
/// arrays, the same way `computeLatencySeconds` and `reliabilityVerdict` are
/// tested without hardware (Task 9 fix round 1, M4).
///
/// `times`/`frameDifferentials` are paired samples: elapsed seconds since the
/// warm-up discard, and `frameDifferential(framesIn:framesOut:)` evaluated at
/// that instant. `linearSlope` needs at least two samples to fit a line;
/// fewer than that (or all `times` identical) makes `driftPPM` `nil`, not a
/// measured `0`.
func soakResult(bufferFrames: UInt32,
                actualOutputBufferFrames: UInt32?,
                actualInputBufferFrames: UInt32?,
                seconds: Double,
                sampleRate: Double,
                stats: PassthroughStats,
                safetyViolations: UInt32,
                safetyTrapOverflowed: Bool,
                times: [Double],
                frameDifferentials: [Double]) -> SoakResult {
    let driftPPM = linearSlope(xs: times, ys: frameDifferentials)
        .map { $0 / sampleRate * 1_000_000 }

    let bufferPeriod = actualOutputBufferFrames.map { Double($0) / sampleRate }
    let procLoadPercent = bufferPeriod.flatMap { period in
        period > 0 ? stats.meanProcSeconds / period * 100 : nil
    }

    return SoakResult(
        bufferFrames: bufferFrames,
        actualOutputBufferFrames: actualOutputBufferFrames,
        actualInputBufferFrames: actualInputBufferFrames,
        seconds: seconds,
        overruns: stats.overruns,
        underruns: stats.underruns,
        driftPPM: driftPPM,
        meanProcSeconds: stats.meanProcSeconds,
        maxProcSeconds: stats.maxProcSeconds,
        procLoadPercent: procLoadPercent,
        safetyViolations: safetyViolations,
        safetyTrapOverflowed: safetyTrapOverflowed
    )
}

/// Runs passthrough for `seconds`, sampling the two devices' cumulative frame
/// counts to recover the drift between their clock domains.
public func runSoak(input: AudioDeviceInfo,
                    output: AudioDeviceInfo,
                    bufferFrames: UInt32,
                    seconds: Double,
                    sampleRate: Double = 44100) throws -> SoakResult {

    let engine = try PassthroughEngine(input: input, output: output,
                                       bufferFrames: bufferFrames,
                                       sampleRate: sampleRate)
    engine.installSafetyTrap()
    try engine.start()
    defer { engine.stop() }

    // `setBufferFrameSize` only means the HAL accepted the request — read
    // back what actually took effect on both devices, mirroring
    // `LatencySweep.runOne` (Task 9 fix round 1, I2).
    let actualOutput = DeviceDiscovery.describe(
        id: output.id, scope: kAudioObjectPropertyScopeOutput)?.bufferFrameSize
    let actualInput = DeviceDiscovery.describe(
        id: input.id, scope: kAudioObjectPropertyScopeInput)?.bufferFrameSize

    // Discard the first second: start-up transients would masquerade as drift.
    Thread.sleep(forTimeInterval: 1.0)

    var times: [Double] = []
    var frameDifferentials: [Double] = []
    let start = Date()

    while Date().timeIntervalSince(start) < seconds {
        // One snapshot per iteration, not two: reading `engine.stats` twice
        // (once for `framesIn`, once for `framesOut`) would let the IOProcs
        // advance between the reads and skew the pair relative to each other.
        let sample = engine.stats
        // Measured directly rather than assumed on a 0.1 s grid: the sleep
        // plus this loop's own work always overshoots slightly, and an
        // assumed grid would bias the fitted slope low by that overshoot.
        times.append(Date().timeIntervalSince(start))
        frameDifferentials.append(frameDifferential(framesIn: sample.framesIn,
                                                     framesOut: sample.framesOut))
        Thread.sleep(forTimeInterval: 0.1)
    }

    return soakResult(
        bufferFrames: bufferFrames,
        actualOutputBufferFrames: actualOutput,
        actualInputBufferFrames: actualInput,
        seconds: seconds,
        sampleRate: sampleRate,
        stats: engine.stats,
        safetyViolations: engine.safetyViolations,
        safetyTrapOverflowed: engine.safetyTrapOverflowed,
        times: times,
        frameDifferentials: frameDifferentials
    )
}
