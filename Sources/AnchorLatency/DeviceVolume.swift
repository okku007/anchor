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

/// The HAL's synthesized main volume control. `kAudioHardwareServiceDeviceProperty_
/// VirtualMainVolume` is not surfaced to Swift, so the selector is spelled out.
private let virtualMainVolumeSelector = AudioObjectPropertySelector(0x766d7663 as UInt32)

/// Reading and writing an output device's own volume.
///
/// Works on any device at any time — the device does not have to be the system
/// output. That is the whole reason this feature is possible: the buds' volume is
/// reachable while the system output sits on BlackHole.
///
/// Main thread / control thread only. Never reachable from an IOProc.
public enum DeviceVolume {

    private static func address(_ selector: AudioObjectPropertySelector,
                                _ element: UInt32) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector,
                                   mScope: kAudioObjectPropertyScopeOutput,
                                   mElement: element)
    }

    private static func isSettable(_ id: AudioObjectID,
                                   _ selector: AudioObjectPropertySelector,
                                   _ element: UInt32) -> Bool {
        var address = Self.address(selector, element)
        guard AudioObjectHasProperty(id, &address) else { return false }
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(id, &address, &settable) == noErr else {
            return false
        }
        return settable.boolValue
    }

    public static func control(of id: AudioObjectID) -> VolumeControl {
        let channels: [UInt32] = [1, 2].filter {
            isSettable(id, kAudioDevicePropertyVolumeScalar, $0)
        }
        return resolveVolumeControl(
            hasMasterScalar: isSettable(id, kAudioDevicePropertyVolumeScalar, 0),
            hasVirtualMain: isSettable(id, virtualMainVolumeSelector, 0),
            settableChannels: channels)
    }

    private static func readScalar(_ id: AudioObjectID,
                                   _ selector: AudioObjectPropertySelector,
                                   _ element: UInt32) -> Float? {
        var address = Self.address(selector, element)
        var size = UInt32(MemoryLayout<Float32>.size)
        var value: Float32 = 0
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr,
              size == UInt32(MemoryLayout<Float32>.size) else {
            return nil
        }
        return value
    }

    @discardableResult
    private static func writeScalar(_ id: AudioObjectID,
                                    _ selector: AudioObjectPropertySelector,
                                    _ element: UInt32,
                                    _ value: Float) -> Bool {
        var address = Self.address(selector, element)
        // Clamped here as well as at the caller: this is a public entry point onto
        // hardware the user is wearing, and the guarantee should not rest on every
        // future caller remembering.
        var scalar = Float32(clampVolume(Double(value)))
        return AudioObjectSetPropertyData(id, &address, 0, nil,
                                          UInt32(MemoryLayout<Float32>.size),
                                          &scalar) == noErr
    }

    /// Nil when the device has no control, or when the ID is dead — which is the
    /// ordinary case a second after the buds disconnect, not an error.
    public static func read(_ id: AudioObjectID, control: VolumeControl) -> Float? {
        switch control {
        case .master:
            return readScalar(id, kAudioDevicePropertyVolumeScalar, 0)
        case .virtualMain:
            return readScalar(id, virtualMainVolumeSelector, 0)
        case .channels(let elements):
            // The first channel stands for the pair. They are written together and
            // only drift if something outside this app moves one of them.
            guard let first = elements.first else { return nil }
            return readScalar(id, kAudioDevicePropertyVolumeScalar, first)
        case .unsupported:
            return nil
        }
    }

    @discardableResult
    public static func write(_ id: AudioObjectID,
                             control: VolumeControl,
                             _ value: Float) -> Bool {
        switch control {
        case .master:
            return writeScalar(id, kAudioDevicePropertyVolumeScalar, 0, value)
        case .virtualMain:
            return writeScalar(id, virtualMainVolumeSelector, 0, value)
        case .channels(let elements):
            guard !elements.isEmpty else { return false }
            var ok = true
            for element in elements {
                // Every channel is attempted even after one fails: leaving the pair
                // half-written is worse than either outcome.
                ok = writeScalar(id, kAudioDevicePropertyVolumeScalar, element, value) && ok
            }
            return ok
        case .unsupported:
            return false
        }
    }
}
