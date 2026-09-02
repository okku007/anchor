import CoreAudio
import Foundation

/// Which control a device actually exposes for its output volume.
///
/// Not an implementation detail worth hiding: the XM5 has no element 0 for volume,
/// so the element to write is a per-device answer. Resolved once per device and
/// again after every reconnect, because a new AudioObjectID carries no promise that
/// the exposure is the same.
public enum VolumeControl: Equatable, Sendable {
    /// `kAudioDevicePropertyVolumeScalar`, element 0.
    case master
    /// The HAL's synthesized main control, `'vmvc'`, element 0.
    case virtualMain
    /// `kAudioDevicePropertyVolumeScalar`, one element per channel.
    case channels([UInt32])
    case unsupported
}

/// A real master control beats the synthesized one, and writing two channels by hand
/// is last because it flattens whatever left/right balance the user had set.
public func resolveVolumeControl(hasMasterScalar: Bool,
                                 hasVirtualMain: Bool,
                                 settableChannels: [UInt32]) -> VolumeControl {
    if hasMasterScalar { return .master }
    if hasVirtualMain { return .virtualMain }
    if !settableChannels.isEmpty { return .channels(settableChannels) }
    return .unsupported
}

/// Into `0...1`, with NaN given a defined answer rather than passed to the HAL.
public func clampVolume(_ value: Double) -> Float {
    guard value.isFinite else { return 0 }
    return Float(min(1, max(0, value)))
}

/// Coalesces slider traffic into at most one HAL write per interval.
///
/// Pure and time-injected so the coalescing is testable without sleeping. The value
/// stays pending until a flush takes it, which is what guarantees the last position
/// of a drag always reaches the device even if the drag ended between ticks.
public struct VolumeWriteThrottle: Sendable {
    public let minInterval: TimeInterval
    private var pending: Float?
    private var lastWrite: Date?

    public init(minInterval: TimeInterval = 0.08) {
        self.minInterval = minInterval
    }

    public mutating func request(_ value: Float) {
        pending = value
    }

    /// The value to write now, or nil when there is nothing to write yet.
    public mutating func flush(now: Date) -> Float? {
        guard let value = pending else { return nil }
        if let lastWrite, now.timeIntervalSince(lastWrite) < minInterval { return nil }
        pending = nil
        self.lastWrite = now
        return value
    }
}
