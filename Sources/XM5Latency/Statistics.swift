import Foundation

public struct Statistics {
    public let median: Double
    public let minimum: Double
    public let maximum: Double
    /// Population standard deviation. For a latency sweep this is the
    /// Bluetooth jitter figure, which matters as much as the median: a steady
    /// 180 ms is usable, a 120–260 ms swing is not.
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
