import CoreAudio
import Foundation

public struct AudioDeviceInfo {
    public let id: AudioObjectID
    public let uid: String
    public let name: String
    public let inputChannels: Int
    public let outputChannels: Int
    public let nominalSampleRate: Double
    public let availableSampleRates: [Double]
    /// All four figures are in frames, scoped to the direction the device was
    /// described in.
    public let latencyFrames: UInt32
    public let safetyOffsetFrames: UInt32
    public let streamLatencyFrames: UInt32
    public let bufferFrameSize: UInt32
    /// Names of the four frame-count properties above (`"latency"`,
    /// `"safety"`, `"stream"`, `"buffer"`) that the HAL refused to answer.
    /// Those fields are then defaulted to 0, which is indistinguishable from
    /// a genuine zero reading unless a caller also checks this list — that
    /// matters because `inputPathSeconds` sums exactly these four figures.
    public let unreadableProperties: [String]

    public init(id: AudioObjectID, uid: String, name: String,
                inputChannels: Int, outputChannels: Int,
                nominalSampleRate: Double, availableSampleRates: [Double],
                latencyFrames: UInt32, safetyOffsetFrames: UInt32,
                streamLatencyFrames: UInt32, bufferFrameSize: UInt32,
                unreadableProperties: [String] = []) {
        self.id = id
        self.uid = uid
        self.name = name
        self.inputChannels = inputChannels
        self.outputChannels = outputChannels
        self.nominalSampleRate = nominalSampleRate
        self.availableSampleRates = availableSampleRates
        self.latencyFrames = latencyFrames
        self.safetyOffsetFrames = safetyOffsetFrames
        self.streamLatencyFrames = streamLatencyFrames
        self.bufferFrameSize = bufferFrameSize
        self.unreadableProperties = unreadableProperties
    }
}

// MARK: - Decisions (pure, unit-tested)

public enum HFPStatus: Equatable, Sendable {
    case ok
    /// The device is running at a telephony rate, which means macOS has
    /// switched the link from A2DP to HFP. See BUILD_SPEC §9.
    case telephonyRate(Double)
    /// The device exposes input channels, which invites macOS to make the
    /// same switch.
    case microphoneExposed
}

public func checkHFP(_ device: AudioDeviceInfo) -> HFPStatus {
    if device.nominalSampleRate > 0 && device.nominalSampleRate <= 24000 {
        return .telephonyRate(device.nominalSampleRate)
    }
    if device.inputChannels > 0 {
        return .microphoneExposed
    }
    return .ok
}

/// Picks the rate to run at. An exact match with `preferred` is required for
/// the spec's no-resampling assumption to hold; otherwise take the highest
/// available and let the report record the deviation.
public func selectSampleRate(available: [Double], preferred: Double) -> Double? {
    if available.contains(preferred) { return preferred }
    return available.max()
}

/// Total input-path delay in seconds. CoreAudio reports these figures
/// accurately for built-in devices, which is what makes subtracting them from
/// the acoustic measurement sound.
public func inputPathSeconds(_ device: AudioDeviceInfo) -> Double {
    guard device.nominalSampleRate > 0 else { return 0 }
    let frames = Double(device.latencyFrames)
        + Double(device.safetyOffsetFrames)
        + Double(device.streamLatencyFrames)
        + Double(device.bufferFrameSize)
    return frames / device.nominalSampleRate
}

// MARK: - HAL access

public enum DeviceDiscovery {

    public static func all() -> [AudioDeviceInfo] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)

        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
                AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr
        else { return [] }

        var ids = [AudioObjectID](repeating: 0,
                                  count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr
        else { return [] }

        // Describe in output scope by default; callers wanting input figures
        // re-describe with the input scope.
        return ids.compactMap { describe(id: $0, scope: kAudioObjectPropertyScopeOutput) }
    }

    public static func describe(id: AudioObjectID,
                                scope: AudioObjectPropertyScope) -> AudioDeviceInfo? {
        guard let uid: String = string(id, kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal) else {
            return nil
        }
        let name = string(id, kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal) ?? "(unnamed)"

        let rate: Float64 = value(id, kAudioDevicePropertyNominalSampleRate,
                                  kAudioObjectPropertyScopeGlobal) ?? 0
        let ranges: [AudioValueRange] = array(id, kAudioDevicePropertyAvailableNominalSampleRates,
                                              kAudioObjectPropertyScopeGlobal)
        // Devices report ranges; for discrete rates minimum == maximum. Some
        // drivers (aggregate devices commonly do) advertise a continuous
        // range instead, so expand each range to the standard rates it
        // contains rather than collapsing it to its maximum.
        let rates = expandSampleRateRanges(ranges)

        var unreadable: [String] = []
        let latency: UInt32? = value(id, kAudioDevicePropertyLatency, scope)
        let safety: UInt32? = value(id, kAudioDevicePropertySafetyOffset, scope)
        let stream = firstStreamLatency(id, scope: scope)
        let buffer: UInt32? = value(id, kAudioDevicePropertyBufferFrameSize,
                                    kAudioObjectPropertyScopeGlobal)
        if latency == nil { unreadable.append("latency") }
        if safety == nil { unreadable.append("safety") }
        if stream == nil { unreadable.append("stream") }
        if buffer == nil { unreadable.append("buffer") }

        return AudioDeviceInfo(
            id: id,
            uid: uid,
            name: name,
            inputChannels: channelCount(id, scope: kAudioObjectPropertyScopeInput),
            outputChannels: channelCount(id, scope: kAudioObjectPropertyScopeOutput),
            nominalSampleRate: Double(rate),
            availableSampleRates: rates,
            latencyFrames: latency ?? 0,
            safetyOffsetFrames: safety ?? 0,
            streamLatencyFrames: stream ?? 0,
            bufferFrameSize: buffer ?? 0,
            unreadableProperties: unreadable
        )
    }

    /// Standard PCM sample rates used to expand continuous `AudioValueRange`s
    /// from `kAudioDevicePropertyAvailableNominalSampleRates`. Drivers for
    /// aggregate/continuous-range devices report a single [min, max]
    /// interval rather than discrete rates; without expanding it,
    /// `availableSampleRates` would only ever contain the two endpoints, so a
    /// device that plainly supports (say) 44100 could be reported as not
    /// supporting it because 44100 never appears in the list.
    private static let standardSampleRates: [Double] = [
        8000, 11025, 16000, 22050, 24000, 32000, 44100, 48000,
        88200, 96000, 176400, 192000
    ]

    /// `internal` rather than `private` so `@testable import` can exercise
    /// this pure logic directly, the same way `checkHFP`/`selectSampleRate`/
    /// `inputPathSeconds` are tested, without touching the HAL.
    static func expandSampleRateRanges(_ ranges: [AudioValueRange]) -> [Double] {
        var rates = Set<Double>()
        for range in ranges {
            if range.mMinimum == range.mMaximum {
                rates.insert(range.mMinimum)
            } else {
                for candidate in standardSampleRates
                where candidate >= range.mMinimum && candidate <= range.mMaximum {
                    rates.insert(candidate)
                }
            }
        }
        return rates.sorted()
    }

    /// Case-insensitive substring match on the device name, restricted to
    /// devices that actually carry channels in `scope`.
    public static func find(nameContains needle: String,
                            scope: AudioObjectPropertyScope) -> AudioDeviceInfo? {
        for device in all() {
            guard device.name.lowercased().contains(needle.lowercased()) else { continue }
            let described = describe(id: device.id, scope: scope)
            guard let described else { continue }
            let channels = scope == kAudioObjectPropertyScopeInput
                ? described.inputChannels : described.outputChannels
            if channels > 0 { return described }
        }
        return nil
    }

    /// True if `id` is still present in the HAL's device list.
    ///
    /// Checked by enumeration rather than by querying the device: a removed device
    /// answers property queries with an error that is indistinguishable from a
    /// transient failure, whereas absence from the list is unambiguous.
    public static func deviceExists(_ id: AudioObjectID) -> Bool {
        all().contains { $0.id == id }
    }

    @discardableResult
    public static func setBufferFrameSize(_ id: AudioObjectID, _ frames: UInt32) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value = frames
        return AudioObjectSetPropertyData(id, &address, 0, nil,
                                          UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }

    @discardableResult
    public static func setNominalSampleRate(_ id: AudioObjectID, _ rate: Double) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value = Float64(rate)
        return AudioObjectSetPropertyData(id, &address, 0, nil,
                                          UInt32(MemoryLayout<Float64>.size), &value) == noErr
    }

    // MARK: Property helpers

    private static func value<T>(_ id: AudioObjectID,
                                 _ selector: AudioObjectPropertySelector,
                                 _ scope: AudioObjectPropertyScope) -> T? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: scope,
            mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        let buffer = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { buffer.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, buffer) == noErr,
              size == UInt32(MemoryLayout<T>.size) else {
            return nil
        }
        return buffer.pointee
    }

    private static func array<T>(_ id: AudioObjectID,
                                 _ selector: AudioObjectPropertySelector,
                                 _ scope: AudioObjectPropertyScope) -> [T] {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: scope,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr,
              size > 0 else { return [] }

        let count = Int(size) / MemoryLayout<T>.size
        guard count > 0 else { return [] }
        size = UInt32(count * MemoryLayout<T>.size)   // never authorize more than we allocated
        let buffer = UnsafeMutablePointer<T>.allocate(capacity: count)
        defer { buffer.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, buffer) == noErr else {
            return []
        }
        return Array(UnsafeBufferPointer(start: buffer, count: Int(size) / MemoryLayout<T>.size))
    }

    private static func string(_ id: AudioObjectID,
                               _ selector: AudioObjectPropertySelector,
                               _ scope: AudioObjectPropertyScope) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: scope,
            mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<CFString?>.size)
        var result: CFString? = nil
        let status = withUnsafeMutablePointer(to: &result) { pointer in
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, pointer)
        }
        guard status == noErr, let result else { return nil }
        return result as String
    }

    private static func channelCount(_ id: AudioObjectID,
                                     scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr,
              size > 0 else { return 0 }

        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: Int(size))
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else {
            return 0
        }
        let list = UnsafeMutableAudioBufferListPointer(
            raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func firstStreamLatency(_ id: AudioObjectID,
                                           scope: AudioObjectPropertyScope) -> UInt32? {
        let streams: [AudioStreamID] = array(id, kAudioDevicePropertyStreams, scope)
        guard let stream = streams.first else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyLatency,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<UInt32>.size)
        var latency: UInt32 = 0
        guard AudioObjectGetPropertyData(stream, &address, 0, nil, &size, &latency) == noErr,
              size == UInt32(MemoryLayout<UInt32>.size) else {
            return nil
        }
        return latency
    }
}

// MARK: - Surviving a reconnect

/// What the HAL's current device list says about an output device already in use.
public enum OutputDeviceChange: Equatable, Sendable {
    /// Still present under the ID we hold.
    case present
    /// Same device (same UID), new ID — a reconnect. Rebind onto this.
    case movedTo(AudioObjectID)
    /// The UID is not in the list at all.
    case gone
}

/// Resolves an in-use output device against a device list, by UID.
///
/// A Bluetooth disconnect destroys the device's `AudioObjectID`, and the
/// reconnect mints a new one for the same hardware. Anything still holding the
/// old ID — an IOProc above all — is bound to a device that no longer exists,
/// which is silence with no error reported anywhere. The UID is the only
/// identity that survives the round trip, so this matches on UID and reports
/// the ID as a consequence rather than the other way round.
///
/// Pure, and takes the device list as an argument, so the reconnect decision is
/// testable without the HAL — see `OutputDeviceReacquireTests`.
public func outputDeviceChange(currentID: AudioObjectID,
                               uid: String,
                               in devices: [AudioDeviceInfo]) -> OutputDeviceChange {
    guard let match = devices.first(where: { $0.uid == uid }) else { return .gone }
    return match.id == currentID ? .present : .movedTo(match.id)
}
