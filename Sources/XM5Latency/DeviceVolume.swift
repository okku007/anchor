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
