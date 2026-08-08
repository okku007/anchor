import Foundation

public struct SoakResult {
    public let bufferFrames: UInt32
    public let seconds: Double
    public let overruns: UInt64
    public let underruns: UInt64
    /// Relative clock error between the two devices, in parts per million.
    /// Positive means the input device runs fast and the ring fills.
    public let driftPPM: Double
    public let meanProcSeconds: Double
    public let maxProcSeconds: Double
    /// Mean IOProc duration as a percentage of the time available per buffer.
    /// This is the meaningful CPU figure for audio work — process-wide CPU
    /// would be dominated by everything that is not the audio thread.
    public let procLoadPercent: Double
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

/// Runs passthrough for `seconds`, sampling the ring fill level to recover the
/// drift between the two clock domains.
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

    // Discard the first second: start-up transients would masquerade as drift.
    Thread.sleep(forTimeInterval: 1.0)

    var times: [Double] = []
    var fills: [Double] = []
    let start = Date()

    while Date().timeIntervalSince(start) < seconds {
        times.append(Date().timeIntervalSince(start))
        fills.append(Double(engine.stats.ringFillFrames))
        Thread.sleep(forTimeInterval: 0.1)
    }

    let stats = engine.stats
    let framesPerSecond = linearSlope(xs: times, ys: fills) ?? 0
    let bufferPeriod = Double(bufferFrames) / sampleRate

    return SoakResult(
        bufferFrames: bufferFrames,
        seconds: seconds,
        overruns: stats.overruns,
        underruns: stats.underruns,
        driftPPM: framesPerSecond / sampleRate * 1_000_000,
        meanProcSeconds: stats.meanProcSeconds,
        maxProcSeconds: stats.maxProcSeconds,
        procLoadPercent: bufferPeriod > 0 ? stats.meanProcSeconds / bufferPeriod * 100 : 0,
        safetyViolations: engine.safetyViolations,
        safetyTrapOverflowed: engine.safetyTrapOverflowed
    )
}
