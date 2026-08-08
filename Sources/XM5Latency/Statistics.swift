import Foundation

public struct Statistics {
    public let median: Double
    public let minimum: Double
    public let maximum: Double
    /// Population standard deviation (sum of squared deviations divided by
    /// `n`, not `n - 1`) of exactly the values handed to `statistics(_:)`.
    ///
    /// It is a description of this sample's spread and nothing more. In
    /// particular it is **not** "the Bluetooth jitter figure": it is taken
    /// about the *mean* rather than the `median` this struct publishes, it
    /// mixes genuine link jitter with correlation error and with any
    /// mis-correlated trial that survived rejection, and one such survivor
    /// moves it far more than it moves the median. It is not a robust
    /// dispersion estimate and must not be used as an agreement test — that
    /// is `consensusCount(_:relativeTolerance:)` below, which is what decides
    /// whether a sample is tight enough to publish at all.
    public let standardDeviation: Double
    public let sampleCount: Int
}

public func statistics(_ values: [Double]) -> Statistics? {
    guard !values.isEmpty else { return nil }

    let sorted = values.sorted()
    let middle = sorted.count / 2
    let median = sorted.count % 2 == 1
        ? sorted[middle]
        : (sorted[middle - 1] + sorted[middle]) / 2

    let mean = values.reduce(0, +) / Double(values.count)
    let variance = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)

    return Statistics(
        median: median,
        minimum: sorted.first!,
        maximum: sorted.last!,
        standardDeviation: variance.squareRoot(),
        sampleCount: values.count
    )
}

/// Size of the largest subset of `values` whose members all agree with a
/// common centre to within `relativeTolerance` (expressed as a fraction of
/// that centre). Each value in turn is tried as the centre and the best count
/// wins. Returns 0 for an empty input, so `consensusCount / count` is only
/// ever evaluated by callers that already know they have samples.
///
/// This exists because *survival is not agreement*. A trial is only rejected
/// when its correlation is weak, and the failure mode that actually threatens
/// this project is the opposite: a strong, confident correlation onto
/// something that is not the direct arrival. Those land far from the true
/// figure while clearing every per-trial gate, so counting survivors says
/// nothing about whether the survivors describe the same physical event.
///
/// Why "largest agreeing subset" rather than a spread statistic:
///
/// - A spread statistic over the whole sample (range, standard deviation)
///   fails the case that must still publish — nine trials at ~290 ms plus one
///   at ~900 ms. One outlier inflates the range to more than twice the
///   median, discarding a result that nine independent trials agree on.
/// - A robust statistic taken about the median (e.g. median absolute
///   deviation) fails the case that must not publish — `[706.6, 679.0,
///   290.0]`. There the outliers are the *majority*: the median is 679.0 and
///   the MAD is 27, about 4% of it, so the sample looks tight precisely
///   because the wrong answer captured the centre.
///
/// Counting the largest agreeing subset survives both, because it never
/// assumes the centre is correct — it only asks how much of the sample
/// concentrates anywhere at all. `[706.6, 679.0, 290.0]` concentrates 2 of 3
/// (67%) at best; nine-at-290-plus-one-at-900 concentrates 9 of 10 (90%).
/// `LatencySweep.consensusFraction` is the bar drawn between those two.
///
/// `relativeTolerance` deliberately does *not* have to be tight enough to
/// separate 679.0 from 706.6 (they differ by 4%); the fraction bar above is
/// what rejects that sample, which frees the tolerance to be generous enough
/// for real link jitter.
///
/// Non-positive values would make a relative window meaningless, so they are
/// only ever matched exactly. `computeLatencySeconds` already rejects any
/// latency `<= 0`, so this is a total-function guard, not a live path.
public func consensusCount(_ values: [Double], relativeTolerance: Double) -> Int {
    guard !values.isEmpty else { return 0 }
    var best = 0
    for centre in values {
        let tolerance = centre > 0 ? centre * relativeTolerance : 0
        var count = 0
        for value in values where abs(value - centre) <= tolerance {
            count += 1
        }
        best = max(best, count)
    }
    return best
}

/// Least-squares gradient of ys against xs. Returns nil when the input is too
/// short or every x is identical, in which case no line is defined.
public func linearSlope(xs: [Double], ys: [Double]) -> Double? {
    guard xs.count == ys.count, xs.count >= 2 else { return nil }

    let n = Double(xs.count)
    let meanX = xs.reduce(0, +) / n
    let meanY = ys.reduce(0, +) / n

    var numerator = 0.0
    var denominator = 0.0
    for i in 0..<xs.count {
        let dx = xs[i] - meanX
        numerator += dx * (ys[i] - meanY)
        denominator += dx * dx
    }
    guard denominator > 0 else { return nil }
    return numerator / denominator
}
