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

    public init(id: AudioObjectID, uid: String, name: String,
                inputChannels: Int, outputChannels: Int,
                nominalSampleRate: Double, availableSampleRates: [Double],
                latencyFrames: UInt32, safetyOffsetFrames: UInt32,
                streamLatencyFrames: UInt32, bufferFrameSize: UInt32) {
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
    }
}

// MARK: - Decisions (pure, unit-tested)

public enum HFPStatus: Equatable {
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
        // Devices report ranges; for discrete rates minimum == maximum.
        let rates = ranges.map { Double($0.mMaximum) }.sorted()

        return AudioDeviceInfo(
            id: id,
            uid: uid,
            name: name,
            inputChannels: channelCount(id, scope: kAudioObjectPropertyScopeInput),
            outputChannels: channelCount(id, scope: kAudioObjectPropertyScopeOutput),
            nominalSampleRate: Double(rate),
            availableSampleRates: rates,
            latencyFrames: value(id, kAudioDevicePropertyLatency, scope) ?? 0,
            safetyOffsetFrames: value(id, kAudioDevicePropertySafetyOffset, scope) ?? 0,
            streamLatencyFrames: firstStreamLatency(id, scope: scope),
            bufferFrameSize: value(id, kAudioDevicePropertyBufferFrameSize,
                                   kAudioObjectPropertyScopeGlobal) ?? 0
        )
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
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, buffer) == noErr else {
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
        let buffer = UnsafeMutablePointer<T>.allocate(capacity: count)
        defer { buffer.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, buffer) == noErr else {
            return []
        }
        return Array(UnsafeBufferPointer(start: buffer, count: count))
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
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else {
            return 0
        }
        let list = UnsafeMutableAudioBufferListPointer(
            raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func firstStreamLatency(_ id: AudioObjectID,
                                           scope: AudioObjectPropertyScope) -> UInt32 {
        let streams: [AudioStreamID] = array(id, kAudioDevicePropertyStreams, scope)
        guard let stream = streams.first else { return 0 }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyLatency,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<UInt32>.size)
        var latency: UInt32 = 0
        guard AudioObjectGetPropertyData(stream, &address, 0, nil, &size, &latency) == noErr else {
            return 0
        }
        return latency
    }
}
