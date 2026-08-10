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
