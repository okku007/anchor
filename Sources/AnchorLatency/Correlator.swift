import Accelerate

public struct CorrelationResult {
    /// Offset, in frames from the start of `signal`, at which the template
    /// best aligns.
    public let peakOffsetFrames: Int
    public let peakValue: Float
    /// Peak divided by the RMS of the whole correlation. A real detection sits
    /// far above the correlation floor; a missed one does not.
    public let snr: Float
}

/// Cross-correlates `signal` against `template` and reports the best alignment.
///
/// `vDSP_conv` performs correlation when the filter stride is positive and
/// convolution when it is negative — this passes a positive stride
/// deliberately. Returns nil when the signal is too short to contain the
/// template.
///
/// Runs offline on the main thread, so allocation here is fine. Do not call it
/// from an IOProc.
public func crossCorrelate(signal: UnsafePointer<Float>,
                           signalCount: Int,
                           template: UnsafePointer<Float>,
                           templateCount: Int) -> CorrelationResult? {
    let resultCount = signalCount - templateCount + 1
    guard resultCount > 0, templateCount > 0 else { return nil }

    var correlation = [Float](repeating: 0, count: resultCount)
    correlation.withUnsafeMutableBufferPointer { output in
        vDSP_conv(signal, 1,
                  template, 1,
                  output.baseAddress!, 1,
                  vDSP_Length(resultCount),
                  vDSP_Length(templateCount))
    }

    // Take magnitude before searching: the chain can invert polarity, and a
    // strong negative peak is just as valid a detection as a positive one.
    var magnitude = [Float](repeating: 0, count: resultCount)
    vDSP_vabs(correlation, 1, &magnitude, 1, vDSP_Length(resultCount))

    var peak: Float = 0
    var peakIndex: vDSP_Length = 0
    vDSP_maxvi(magnitude, 1, &peak, &peakIndex, vDSP_Length(resultCount))

    var rms: Float = 0
    vDSP_rmsqv(magnitude, 1, &rms, vDSP_Length(resultCount))

    return CorrelationResult(
        peakOffsetFrames: Int(peakIndex),
        peakValue: peak,
        snr: rms > 0 ? peak / rms : 0
    )
}
