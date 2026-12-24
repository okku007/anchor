import AnchorTracking

/// Whether a control can act, and if not, why not. The reason is not optional in
/// spirit: a disabled control with no explanation is a dead end for the user.
public struct Availability: Equatable, Sendable {
    public let enabled: Bool
    public let reason: String?

    public init(enabled: Bool, reason: String?) {
        self.enabled = enabled
        self.reason = reason
    }
}

/// Cycling the Bluetooth link only helps when the sensor is missing while the buds
/// are otherwise fine. Offering it while tracking works invites someone to break a
/// working session.
public func reconnectAvailability(for snapshot: SessionSnapshot) -> Availability {
    guard snapshot.engineRunning else {
        return Availability(enabled: false, reason: "Spatial audio is not running")
    }
    switch snapshot.tracking {
    case .removed, .searching:
        return Availability(enabled: true, reason: nil)
    case .tracking, .stalled:
        return Availability(enabled: false, reason: "Head tracking is already working")
    }
}

/// §3.3's sweep solves for the sensor's axis, so it needs the sensor itself and the
/// sensor as the active source.
public func calibrateAvailability(for snapshot: SessionSnapshot) -> Availability {
    guard snapshot.source == .sensor else {
        return Availability(enabled: false, reason: "Switch to the sensor first")
    }
    switch snapshot.tracking {
    case .tracking, .stalled:
        return Availability(enabled: true, reason: nil)
    case .removed, .searching:
        return Availability(enabled: false, reason: "Calibration needs the head tracker")
    }
}

/// The slider writes the buds' own hardware volume, so it needs both a running
/// engine and a device that exposes a control. Multipoint and HFP both land in the
/// second refusal.
public func volumeAvailability(for snapshot: SessionSnapshot) -> Availability {
    guard snapshot.engineRunning else {
        return Availability(enabled: false, reason: "Spatial audio is not running")
    }
    guard snapshot.outputVolume != nil else {
        return Availability(enabled: false, reason: "This output has no volume control")
    }
    return Availability(enabled: true, reason: nil)
}
