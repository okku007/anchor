import CoreAudio
import Foundation

/// Which device the system was using before we took over.
///
/// A UID, never an AudioObjectID: IDs do not survive a reconnect, and a stale one
/// would restore the wrong device or none at all.
public struct RoutingMarker: Equatable, Sendable, Codable {
    public let previousDeviceUID: String
    public init(previousDeviceUID: String) {
        self.previousDeviceUID = previousDeviceUID
    }
}

public enum RoutingRepair: Equatable, Sendable {
    case nothingToDo
    case restore(uid: String)
    case clearStaleMarker
}

/// What to do about a marker found at launch.
///
/// The marker is written before the switch to BlackHole, so its presence at launch
/// means a previous run did not clean up - force-quit, crash, or a kill. Repair only
/// when the symptom is still there: output is BlackHole and nothing is rendering.
public func routingRepair(marker: RoutingMarker?,
                          engineRunning: Bool,
                          currentOutputIsBlackHole: Bool) -> RoutingRepair {
    guard let marker else { return .nothingToDo }
    if engineRunning { return .nothingToDo }
    return currentOutputIsBlackHole ? .restore(uid: marker.previousDeviceUID)
                                    : .clearStaleMarker
}

/// Whether a UID names a BlackHole device.
///
/// Matched on the name as well as our own UID for the same reason the session matches
/// the current output that way: a 16ch variant is just as silent to sit on as the 2ch
/// one we render through.
public func isBlackHole(uid: String, ourBlackHoleUID: String) -> Bool {
    uid == ourBlackHoleUID || uid.localizedCaseInsensitiveContains("blackhole")
}

/// Which device to hand the system output back to when a session ends.
///
/// The remembered device wins whenever it is still here - including when it IS
/// BlackHole, because a user whose setup routes through BlackHole made that choice and
/// overriding it would be second-guessing them.
///
/// When it is absent, something still has to be chosen, and the old behaviour of
/// choosing nothing left the system on BlackHole: a null sink, so the user hears
/// silence with nothing on screen explaining it. On this machine the remembered device
/// is usually the earbuds, which makes "the remembered device is gone" the ordinary
/// case rather than a rare one. macOS falls back to the built-in output when Bluetooth
/// headphones vanish; matching that is both predictable and audible.
///
/// The fallback never picks BlackHole. Restoring silence the user asked for is
/// respecting a choice; choosing silence for them is the bug.
public func restoreTarget(markedUID: String,
                          availableOutputUIDs: [String],
                          blackHoleUID: String,
                          builtInUID: String = "BuiltInSpeakerDevice") -> String? {
    if availableOutputUIDs.contains(markedUID) { return markedUID }
    let audible = availableOutputUIDs.filter { !isBlackHole(uid: $0, ourBlackHoleUID: blackHoleUID) }
    return audible.first(where: { $0 == builtInUID }) ?? audible.first
}

/// The system's default output device, by UID.
///
/// Main thread / control thread only. Never reachable from an IOProc.
public enum SystemOutput {

    private static let address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    public static func currentUID() -> String? {
        var address = Self.address
        var id = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                         &address, 0, nil, &size, &id) == noErr else {
            return nil
        }
        return DeviceDiscovery.describe(id: id, scope: kAudioObjectPropertyScopeOutput)?.uid
    }

    /// Resolves the UID to a current ID first, because IDs do not survive reconnects.
    @discardableResult
    public static func set(uid: String) -> Bool {
        guard let device = DeviceDiscovery.all().first(where: { $0.uid == uid }) else {
            return false
        }
        var address = Self.address
        var id = device.id
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                          &address, 0, nil,
                                          UInt32(MemoryLayout<AudioObjectID>.size),
                                          &id) == noErr
    }
}

/// Where the marker lives. Beside the saved calibration, so everything this tool
/// persists is in one place the user can delete.
public func defaultRoutingMarkerURL() -> URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                        in: .userDomainMask)[0]
        .appendingPathComponent("xm5-latency", isDirectory: true)
    try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base.appendingPathComponent("output-routing.json")
}

public struct RoutingMarkerStore {
    private let url: URL

    public init(url: URL) { self.url = url }

    /// Unreadable or malformed reads as absent. A truncated write from a crash must
    /// not cost the next launch; losing the marker costs one manual output change.
    public func load() -> RoutingMarker? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(RoutingMarker.self, from: data)
    }

    public func save(_ marker: RoutingMarker) throws {
        try JSONEncoder().encode(marker).write(to: url, options: .atomic)
    }

    public func clear() {
        try? FileManager.default.removeItem(at: url)
    }
}
