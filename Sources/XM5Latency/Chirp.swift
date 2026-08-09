import Foundation

/// Generates the measurement stimulus.
///
/// A raw impulse is the obvious choice and the wrong one: AAC smears it, and a
/// single-sample click can be attenuated to nothing. A short linear chirp has a
/// sharp autocorrelation peak, survives lossy coding, and is far more robust to
/// background noise than an impulse of the same peak amplitude.
public enum Chirp {

    /// Hann-windowed linear frequency sweep, normalised to ±1.
    /// The window is what keeps the stimulus itself from clicking.
    public static func generate(sampleRate: Double,
                                duration: Double,
                                startHz: Double,
                                endHz: Double) -> [Float] {
        let count = Int(sampleRate * duration)
        precondition(count > 1, "chirp must be at least two samples long")

        let sweepRate = (endHz - startHz) / duration
        var output = [Float](repeating: 0, count: count)

        for i in 0..<count {
            let t = Double(i) / sampleRate
            let phase = 2 * Double.pi * (startHz * t + 0.5 * sweepRate * t * t)
            let window = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(count - 1))
            output[i] = Float(sin(phase) * window)
        }
        return output
    }
}
